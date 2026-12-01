const std = @import("std");
const Allocator = std.mem.Allocator;
const posix = std.posix;
const Buffer = @import("buffer.zig").Buffer;
const terminal = @import("terminal.zig");
const renderer_mod = @import("renderer.zig");
const Renderer = renderer_mod.Renderer;
const Style = renderer_mod.Style;
const Rgb = renderer_mod.Rgb;
const theme_mod = @import("theme.zig");
const Theme = theme_mod.Theme;
const ts = @import("treesitter.zig");
const fff = @import("fff.zig");
const mb_mod = @import("minibuffer.zig");
const qf_mod = @import("quickfix.zig");
const vim_mod = @import("vim.zig");
const lsp_mod = @import("lsp.zig");
const format_mod = @import("format.zig");
const regex_mod = @import("regex.zig");
const oil_mod = @import("oil.zig");
const grapple_mod = @import("grapple.zig");
const git_mod = @import("git.zig");
const kitty_gfx = @import("kitty_gfx.zig");

pub const BufferSlot = struct {
    buf: Buffer,
    hl: ts.Highlighter,
    cursor: usize = 0,
    scroll_row: usize = 0,
    scroll_col: usize = 0,
    abs_path: ?[]u8 = null,
    uri: ?[]u8 = null,
    lsp_opened: bool = false,
    lsp_synced_version: u64 = 0,
    oil: ?oil_mod.OilState = null,
    image: ?kitty_gfx.LoadedImage = null,

    // Cached Git diff bases, live gutter marks, hunks, and merge conflict blocks
    git_head_text: ?[]u8 = null,
    git_index_text: ?[]u8 = null,
    git_marks: std.ArrayList(git_mod.LineMark) = .empty,
    git_hunks: std.ArrayList(git_mod.Hunk) = .empty,
    git_conflicts: std.ArrayList(git_mod.ConflictBlock) = .empty,
    git_computed_version: u64 = std.math.maxInt(u64),

    pub fn deinit(self: *BufferSlot, allocator: Allocator) void {
        self.hl.deinit();
        self.buf.deinit();
        if (self.abs_path) |p| allocator.free(p);
        if (self.uri) |u| allocator.free(u);
        if (self.oil) |*o| o.deinit(allocator);
        if (self.image) |*im| im.deinit(allocator);
        if (self.git_head_text) |h| allocator.free(h);
        if (self.git_index_text) |idx| allocator.free(idx);
        self.git_marks.deinit(allocator);
        self.git_hunks.deinit(allocator);
        self.git_conflicts.deinit(allocator);
    }

    pub fn displayName(self: *const BufferSlot) []const u8 {
        return self.buf.file_path orelse "[No Name]";
    }
};

const JumpSpot = struct {
    buf_idx: usize,
    offset: usize,
};

const SubConfirmState = struct {
    regex: regex_mod.Regex,
    replacement: []u8,
    global: bool,
    cur_line: usize,
    end_line: usize,
    search_col: usize,
    active_match: regex_mod.MatchSpan, // buffer byte offsets [start, end)
    replaced_count: usize = 0,
    modified_lines: usize = 0,
    last_modified_line: ?usize = null,

    fn deinit(self: *SubConfirmState, allocator: Allocator) void {
        self.regex.deinit();
        allocator.free(self.replacement);
    }
};

pub const Editor = struct {
    allocator: Allocator,
    io: std.Io,
    home_dir: ?[]const u8,
    cwd_path: []u8,

    theme: *const Theme,
    renderer: Renderer,
    parser: terminal.InputParser,

    ts_rt: ?ts.TsRuntime,
    fff_finder: fff.FffFinder,
    fff_search_resp: fff.SearchResponse = .{},
    fff_grep_resp: fff.GrepResponse = .{},

    buffers: std.ArrayList(BufferSlot) = .empty,
    active_buf: usize = 0,

    vim: vim_mod.VimState,
    minibuffer: mb_mod.Minibuffer,
    quickfix: qf_mod.QuickfixList,
    lsp: lsp_mod.LspClient,
    grapple: grapple_mod.GrappleList,
    git: git_mod.GitRepo,
    conflict_menu_block: ?usize = null,

    // Search state (Neovim-style regex + hlsearch + interactive :s/.../.../c)
    last_search: std.ArrayList(u8) = .empty,
    last_search_backward: bool = false,
    search_regex: ?regex_mod.Regex = null,
    search_hl_active: bool = false,
    search_matches: std.ArrayList(regex_mod.MatchSpan) = .empty,
    sub_confirm: ?SubConfirmState = null,

    // Jump list (Ctrl-o / Ctrl-i)
    jumps: std.ArrayList(JumpSpot) = .empty,
    jump_idx: usize = 0,

    // Hover & completion popups + Kitty Graphics Protocol state
    hover_text: ?[]u8 = null,
    completions: std.ArrayList(lsp_mod.CompletionItem) = .empty,
    comp_selected: usize = 0,
    comp_active: bool = false,

    win_xpixel: u16 = 0,
    win_ypixel: u16 = 0,
    next_image_id: u32 = 1,
    preview_image: ?kitty_gfx.LoadedImage = null,
    active_gfx_id: u32 = 0,
    active_gfx_rect: ?kitty_gfx.PlacementRect = null,
    gfx_out_buf: std.ArrayList(u8) = .empty,

    // Reusable per-frame scratch buffers (zero steady-state allocs)
    hl_spans: std.ArrayList(ts.HighlightSpan) = .empty,
    line_scratch: std.ArrayList(u8) = .empty,

    status_msg: [256]u8 = undefined,
    status_msg_len: usize = 0,
    status_is_error: bool = false,
    format_on_save: bool = true,
    organize_imports_on_save: bool = true,
    relative_line_numbers: bool = false,
    running: bool = true,

    pub fn init(
        allocator: Allocator,
        io: std.Io,
        environ_map: *const std.process.Environ.Map,
        rows: u16,
        cols: u16,
        initial_theme: *const Theme,
    ) !Editor {
        const cwd_z = try std.process.currentPathAlloc(io, allocator);
        defer allocator.free(cwd_z);
        const cwd_path = try allocator.dupe(u8, cwd_z);
        errdefer allocator.free(cwd_path);

        const home_dir = environ_map.get("HOME");
        const ts_rt = ts.TsRuntime.load();
        const finder = try fff.FffFinder.init(allocator, io, cwd_path);
        const qf = try qf_mod.QuickfixList.init(allocator);
        const rend = try Renderer.init(allocator, rows, cols);
        const grap = try grapple_mod.GrappleList.init(allocator, io, cwd_path, home_dir);
        const git_repo = try git_mod.GitRepo.init(allocator, io, cwd_path);

        var ed = Editor{
            .allocator = allocator,
            .io = io,
            .home_dir = home_dir,
            .cwd_path = cwd_path,
            .theme = initial_theme,
            .renderer = rend,
            .parser = terminal.InputParser.init(allocator),
            .ts_rt = ts_rt,
            .fff_finder = finder,
            .vim = vim_mod.VimState.init(allocator),
            .minibuffer = mb_mod.Minibuffer.init(allocator),
            .quickfix = qf,
            .lsp = lsp_mod.LspClient.init(allocator, io),
            .grapple = grap,
            .git = git_repo,
        };

        // Start with one empty scratch buffer (replaced if user passes a file arg)
        try ed.createEmptyBuffer();
        return ed;
    }

    pub fn deinit(self: *Editor) void {
        self.saveCurrentGrappleCursor();
        self.grapple.deinit();
        self.git.deinit();
        self.lsp.deinit();
        for (self.buffers.items) |*slot| slot.deinit(self.allocator);
        self.buffers.deinit(self.allocator);
        if (self.ts_rt) |*rt| rt.deinit();
        self.fff_search_resp.deinit(self.allocator);
        self.fff_grep_resp.deinit(self.allocator);
        self.fff_finder.deinit();
        self.vim.deinit();
        self.minibuffer.deinit();
        self.quickfix.deinit();
        self.last_search.deinit(self.allocator);
        if (self.search_regex) |*re| re.deinit();
        self.search_matches.deinit(self.allocator);
        if (self.sub_confirm) |*sc| sc.deinit(self.allocator);
        self.jumps.deinit(self.allocator);
        if (self.hover_text) |h| self.allocator.free(h);
        if (self.preview_image) |*pm| pm.deinit(self.allocator);
        self.gfx_out_buf.deinit(self.allocator);
        self.clearCompletions();
        self.completions.deinit(self.allocator);
        self.hl_spans.deinit(self.allocator);
        self.line_scratch.deinit(self.allocator);
        self.parser.deinit();
        self.renderer.deinit();
        self.allocator.free(self.cwd_path);
    }

    fn clearCompletions(self: *Editor) void {
        for (self.completions.items) |it| {
            self.allocator.free(it.label);
            self.allocator.free(it.insert_text);
            self.allocator.free(it.detail);
        }
        self.completions.clearRetainingCapacity();
        self.comp_selected = 0;
        self.comp_active = false;
    }

    fn clearHover(self: *Editor) void {
        if (self.hover_text) |h| {
            self.allocator.free(h);
            self.hover_text = null;
        }
    }

    fn clearPreviewImage(self: *Editor) void {
        if (self.preview_image) |*pm| {
            pm.deinit(self.allocator);
            self.preview_image = null;
        }
    }

    fn allocImageId(self: *Editor) u32 {
        const id = self.next_image_id;
        self.next_image_id +%= 1;
        if (self.next_image_id == 0) self.next_image_id = 1;
        return id;
    }

    fn openImageBuffer(self: *Editor, abs_path: []const u8, display_path: []const u8) !void {
        // Switch if already open
        for (self.buffers.items, 0..) |*slot, idx| {
            if (slot.abs_path) |ap| {
                if (std.mem.eql(u8, ap, abs_path)) {
                    if (self.active_buf != idx) self.vim.clearExtraCursors(false);
                    self.active_buf = idx;
                    self.vim.mode = .normal;
                    self.vim.resetPending();
                    self.updateWindowTitle();
                    return;
                }
            }
        }

        const loaded = kitty_gfx.loadImage(self.allocator, self.io, abs_path, self.allocImageId()) catch |err| {
            self.setMessage(true, "Cannot display image {s}: {s}", .{ display_path, @errorName(err) });
            return;
        };

        var buf = try Buffer.init(self.allocator);
        try buf.setFilePath(display_path);
        const rt_ptr: ?*const ts.TsRuntime = if (self.ts_rt) |*r| r else null;
        const slot = BufferSlot{
            .buf = buf,
            .hl = ts.Highlighter.init(self.allocator, rt_ptr),
            .abs_path = try self.allocator.dupe(u8, abs_path),
            .image = loaded,
        };

        if (self.buffers.items.len == 1 and
            self.buffers.items[0].buf.file_path == null and
            !self.buffers.items[0].buf.dirty and
            self.buffers.items[0].buf.len() == 0 and
            self.buffers.items[0].image == null)
        {
            self.buffers.items[0].deinit(self.allocator);
            self.buffers.items[0] = slot;
            self.active_buf = 0;
        } else {
            try self.buffers.append(self.allocator, slot);
            self.active_buf = self.buffers.items.len - 1;
        }

        self.vim.clearExtraCursors(false);
        self.vim.cursor = 0;
        self.vim.mode = .normal;
        self.vim.resetPending();
        self.updateWindowTitle();
        const im = self.currentSlot().image.?;
        self.setMessage(false, "Image: {s} ({s} · {d}x{d} · {d} KB · +/_ zoom · 0 fit · - parent)", .{
            display_path,
            im.format.label(),
            im.width,
            im.height,
            (im.orig_size_bytes + 1023) / 1024,
        });
    }

    fn previewImagePath(self: *Editor, raw_path: []const u8) !bool {
        const slot = self.currentSlot();
        const base_dir = if (slot.abs_path) |ap|
            (std.fs.path.dirname(ap) orelse self.cwd_path)
        else
            self.cwd_path;

        const resolved = if (std.fs.path.isAbsolute(raw_path))
            try std.fs.path.resolve(self.allocator, &.{raw_path})
        else
            try std.fs.path.resolve(self.allocator, &.{ base_dir, raw_path });
        defer self.allocator.free(resolved);

        // Fallback to cwd-relative if buffer-dir-relative doesn't exist
        const final_path = blk: {
            if (std.Io.Dir.cwd().access(self.io, resolved, .{})) |_| {
                break :blk try self.allocator.dupe(u8, resolved);
            } else |_| {}
            if (!std.fs.path.isAbsolute(raw_path)) {
                const cwd_rel = try std.fs.path.resolve(self.allocator, &.{ self.cwd_path, raw_path });
                if (std.Io.Dir.cwd().access(self.io, cwd_rel, .{})) |_| {
                    break :blk cwd_rel;
                } else |_| {
                    self.allocator.free(cwd_rel);
                }
            }
            return false;
        };
        defer self.allocator.free(final_path);

        const loaded = kitty_gfx.loadImage(self.allocator, self.io, final_path, self.allocImageId()) catch |err| {
            self.setMessage(true, "Cannot preview image {s}: {s}", .{ raw_path, @errorName(err) });
            return true;
        };
        self.clearPreviewImage();
        self.preview_image = loaded;
        return true;
    }

    fn tryPreviewImageUnderCursor(self: *Editor) !bool {
        const slot = self.currentSlot();
        if (slot.image != null) return false;
        const pt = slot.buf.byteToPoint(self.vim.cursor);
        const line_bytes = try slot.buf.lineSlice(pt.row, &self.line_scratch);
        const raw = kitty_gfx.extractImagePathInLine(line_bytes, pt.col) orelse return false;
        const dup = try self.allocator.dupe(u8, raw);
        defer self.allocator.free(dup);
        return try self.previewImagePath(dup);
    }

    pub fn setMessage(self: *Editor, is_err: bool, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&self.status_msg, fmt, args) catch self.status_msg[0..0];
        self.status_msg_len = s.len;
        self.status_is_error = is_err;
    }

    pub fn clearMessage(self: *Editor) void {
        self.status_msg_len = 0;
        self.status_is_error = false;
    }

    fn currentSlot(self: *Editor) *BufferSlot {
        return &self.buffers.items[self.active_buf];
    }

    fn createEmptyBuffer(self: *Editor) !void {
        const buf = try Buffer.init(self.allocator);
        const rt_ptr: ?*const ts.TsRuntime = if (self.ts_rt) |*r| r else null;
        try self.buffers.append(self.allocator, .{
            .buf = buf,
            .hl = ts.Highlighter.init(self.allocator, rt_ptr),
        });
    }

    pub fn openFile(self: *Editor, raw_path: []const u8, line_1: ?u32, col_1: ?u32) !void {
        // Parse optional `path:line:col` CLI syntax
        var path = raw_path;
        var target_line = line_1;
        var target_col = col_1;
        if (target_line == null) {
            if (std.mem.lastIndexOfScalar(u8, raw_path, ':')) |c_idx| {
                if (std.fmt.parseInt(u32, raw_path[c_idx + 1 ..], 10)) |num1| {
                    const before = raw_path[0..c_idx];
                    if (std.mem.lastIndexOfScalar(u8, before, ':')) |c2| {
                        if (std.fmt.parseInt(u32, before[c2 + 1 ..], 10)) |num2| {
                            path = before[0..c2];
                            target_line = num2;
                            target_col = num1;
                        } else |_| {
                            path = before;
                            target_line = num1;
                        }
                    } else {
                        path = before;
                        target_line = num1;
                    }
                } else |_| {}
            }
        }

        // Save current buffer's cursor & record jump spot
        if (self.buffers.items.len > 0) {
            self.currentSlot().cursor = self.vim.cursor;
            self.saveCurrentGrappleCursor();
            try self.pushJump(self.active_buf, self.vim.cursor);
        }

        // Resolve canonical absolute path (resolving `./`, `../`, and symlinks so gopls matches `go list`)
        const abs_path = blk: {
            if (std.Io.Dir.cwd().realPathFileAlloc(self.io, path, self.allocator)) |rp| {
                const duped = try self.allocator.dupe(u8, rp);
                self.allocator.free(rp);
                break :blk duped;
            } else |_| {}
            if (std.fs.path.isAbsolute(path)) {
                break :blk try std.fs.path.resolve(self.allocator, &.{path});
            }
            break :blk try std.fs.path.resolve(self.allocator, &.{ self.cwd_path, path });
        };
        defer self.allocator.free(abs_path);

        // Detect directory -> open `oil.nvim`-style editable directory buffer!
        if (std.Io.Dir.openDirAbsolute(self.io, abs_path, .{})) |opened_dir| {
            opened_dir.close(self.io);
            try self.openDirectory(abs_path, null);
            return;
        } else |_| {}

        // Detect image file -> open via Kitty Graphics Protocol!
        if (kitty_gfx.detectFormatFromPath(abs_path) != null) {
            try self.openImageBuffer(abs_path, path);
            return;
        }

        // If already open, switch directly to it
        for (self.buffers.items, 0..) |*slot, idx| {
            if (slot.abs_path) |ap| {
                if (std.mem.eql(u8, ap, abs_path)) {
                    if (self.active_buf != idx) self.vim.clearExtraCursors(false);
                    self.active_buf = idx;
                    self.vim.cursor = slot.cursor;
                    self.vim.use_tabs = (slot.hl.lang_id == .go);
                    self.jumpToLineCol(target_line, target_col);
                    self.updateWindowTitle();
                    return;
                }
            }
        }

        // Read file from disk (or start new file if not found)
        const content_opt: ?[]u8 = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(256 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => {
                self.setMessage(true, "Cannot open {s}: {s}", .{ path, @errorName(err) });
                return;
            },
        };
        defer if (content_opt) |c| self.allocator.free(c);

        var buf = if (content_opt) |c|
            try Buffer.initFromSlice(self.allocator, c)
        else
            try Buffer.init(self.allocator);
        try buf.setFilePath(path);

        const rt_ptr: ?*const ts.TsRuntime = if (self.ts_rt) |*r| r else null;
        var hl = ts.Highlighter.init(self.allocator, rt_ptr);
        const lang = ts.LanguageId.fromPath(path);
        hl.setLanguage(self.io, lang, self.home_dir);
        hl.update(&buf);

        const slot = BufferSlot{
            .buf = buf,
            .hl = hl,
            .abs_path = try self.allocator.dupe(u8, abs_path),
            .uri = try lsp_mod.pathToUri(self.allocator, abs_path),
        };

        // Replace initial unnamed empty scratch buffer if unmodified
        if (self.buffers.items.len == 1 and
            self.buffers.items[0].buf.file_path == null and
            !self.buffers.items[0].buf.dirty and
            self.buffers.items[0].buf.len() == 0)
        {
            self.buffers.items[0].deinit(self.allocator);
            self.buffers.items[0] = slot;
            self.active_buf = 0;
        } else {
            try self.buffers.append(self.allocator, slot);
            self.active_buf = self.buffers.items.len - 1;
        }

        self.vim.clearExtraCursors(false);
        self.vim.cursor = 0;
        self.vim.mode = .normal;
        self.vim.resetPending();
        self.vim.use_tabs = (self.currentSlot().hl.lang_id == .go);
        self.jumpToLineCol(target_line, target_col);
        self.updateWindowTitle();
        self.refreshBufferGitBase(self.currentSlot());

        // Auto-start LSP server if supported and not yet running for this language
        self.ensureLspForCurrent() catch {};
        self.setMessage(false, "\"{s}\" {d}L, {d}B", .{
            path,
            self.currentSlot().buf.lineCount(),
            self.currentSlot().buf.len(),
        });
    }

    fn openDirectory(self: *Editor, abs_dir_path: []const u8, focus_entry: ?[]const u8) !void {
        const show_hidden = if (self.buffers.items.len > 0)
            (if (self.currentSlot().oil) |o| o.show_hidden else false)
        else
            false;

        var listing = oil_mod.readListing(self.allocator, self.io, abs_dir_path, show_hidden) catch |err| {
            self.setMessage(true, "Cannot open directory {s}: {s}", .{ abs_dir_path, @errorName(err) });
            return;
        };
        defer listing.deinit(self.allocator);

        // Reuse an existing oil buffer for this directory if already open
        for (self.buffers.items, 0..) |*slot, idx| {
            if (slot.oil) |*o| {
                if (std.mem.eql(u8, o.dir_path, abs_dir_path)) {
                    o.show_hidden = show_hidden;
                    o.replaceOrigLines(self.allocator, &listing.lines);
                    try self.resetBufferText(&slot.buf, listing.text);
                    self.active_buf = idx;
                    self.vim.clearExtraCursors(false);
                    self.vim.mode = .normal;
                    self.vim.use_tabs = false;
                    self.focusOilEntry(slot, focus_entry);
                    self.updateWindowTitle();
                    self.setMessage(false, "oil: {s} ({d} items · Enter open · - up · g. hidden · :w apply)", .{
                        abs_dir_path,
                        o.orig_lines.items.len,
                    });
                    return;
                }
            }
        }

        var buf = try Buffer.initFromSlice(self.allocator, listing.text);
        var display_buf: [512]u8 = undefined;
        const oil_label = std.fmt.bufPrint(&display_buf, "oil://{s}", .{abs_dir_path}) catch abs_dir_path;
        try buf.setFilePath(oil_label);

        var oil_state = try oil_mod.OilState.init(self.allocator, abs_dir_path, show_hidden);
        oil_state.replaceOrigLines(self.allocator, &listing.lines);

        const rt_ptr: ?*const ts.TsRuntime = if (self.ts_rt) |*r| r else null;
        const slot = BufferSlot{
            .buf = buf,
            .hl = ts.Highlighter.init(self.allocator, rt_ptr),
            .abs_path = try self.allocator.dupe(u8, abs_dir_path),
            .oil = oil_state,
        };

        // Replace initial unnamed empty scratch buffer if unmodified
        if (self.buffers.items.len == 1 and
            self.buffers.items[0].buf.file_path == null and
            !self.buffers.items[0].buf.dirty and
            self.buffers.items[0].buf.len() == 0)
        {
            self.buffers.items[0].deinit(self.allocator);
            self.buffers.items[0] = slot;
            self.active_buf = 0;
        } else {
            try self.buffers.append(self.allocator, slot);
            self.active_buf = self.buffers.items.len - 1;
        }

        self.vim.clearExtraCursors(false);
        self.vim.mode = .normal;
        self.vim.resetPending();
        self.vim.use_tabs = false;
        self.focusOilEntry(self.currentSlot(), focus_entry);
        self.updateWindowTitle();
        self.setMessage(false, "oil: {s} ({d} items · Enter open · - up · g. hidden · :w apply)", .{
            abs_dir_path,
            self.currentSlot().oil.?.orig_lines.items.len,
        });
    }

    fn resetBufferText(self: *Editor, buf: *Buffer, new_text: []const u8) !void {
        const old_rec = buf.recording_undo;
        buf.recording_undo = false;
        defer buf.recording_undo = old_rec;
        if (buf.len() > 0) try buf.delete(0, buf.len(), 0);
        if (new_text.len > 0) try buf.insert(0, new_text, 0);
        buf.dirty = false;
        _ = self;
    }

    fn focusOilEntry(self: *Editor, slot: *BufferSlot, focus_entry: ?[]const u8) void {
        self.vim.cursor = 0;
        if (focus_entry) |target| {
            const o = slot.oil orelse return;
            for (o.orig_lines.items, 0..) |line_text, idx| {
                if (std.mem.eql(u8, line_text, target)) {
                    self.vim.cursor = slot.buf.lineStart(idx);
                    break;
                }
            }
        }
        self.vim.clampCursor(&slot.buf);
        self.vim.updateDesiredCol(&slot.buf);
        self.centerViewport();
    }

    fn refreshOilBuffer(self: *Editor, slot: *BufferSlot) !void {
        const o = &(slot.oil orelse return);
        var listing = try oil_mod.readListing(self.allocator, self.io, o.dir_path, o.show_hidden);
        defer listing.deinit(self.allocator);
        o.replaceOrigLines(self.allocator, &listing.lines);
        const cur_row = slot.buf.byteToLine(self.vim.cursor);
        try self.resetBufferText(&slot.buf, listing.text);
        self.vim.cursor = slot.buf.lineStart(@min(cur_row, slot.buf.lineCount() -| 1));
        self.vim.clampCursor(&slot.buf);
        self.vim.updateDesiredCol(&slot.buf);
        self.ensureCursorVisible();
    }

    fn jumpToLineCol(self: *Editor, line_1: ?u32, col_1: ?u32) void {
        const slot = self.currentSlot();
        if (line_1) |l1| {
            const row: u32 = if (l1 > 0) l1 - 1 else 0;
            const col: u32 = if (col_1) |c1| (if (c1 > 0) c1 - 1 else 0) else 0;
            self.vim.cursor = slot.buf.pointToByte(.{ .row = row, .col = col });
            self.vim.clampCursor(&slot.buf);
            self.vim.updateDesiredCol(&slot.buf);
            self.centerViewport();
        }
    }

    fn saveCurrentBuffer(self: *Editor) !void {
        const slot = self.currentSlot();

        // Oil directory buffer: apply filesystem creates / renames / deletes on `:w`!
        if (slot.oil) |*oil_state| {
            const text = try slot.buf.toOwnedSlice(self.allocator);
            defer self.allocator.free(text);
            const summary = oil_mod.applyEdits(self.allocator, self.io, oil_state, text) catch |err| {
                self.setMessage(true, "oil apply failed: {s}", .{@errorName(err)});
                return;
            };
            try self.refreshOilBuffer(slot);
            self.setMessage(false, "oil: +{d} created, ~{d} renamed, -{d} deleted", .{
                summary.created,
                summary.renamed,
                summary.deleted,
            });
            return;
        }

        const path = slot.buf.file_path orelse {
            self.setMessage(true, "No file name (use :w <filename>)", .{});
            return;
        };

        var did_imports = false;
        var did_format = false;

        // 1. Auto-organize imports on save (gopls -> goimports -> native Go organizer)
        if (self.organize_imports_on_save) {
            self.syncLspChanges();
            const imp_res = format_mod.organizeImports(
                self.allocator,
                self.io,
                &self.lsp,
                slot.hl.lang_id,
                slot.abs_path,
                &slot.buf,
                self.vim.cursor,
            ) catch format_mod.FormatOutcome{ .cursor = self.vim.cursor };
            self.vim.cursor = imp_res.cursor;
            did_imports = imp_res.changed;
        }

        // 2. Format on save (LSP formatting -> gofmt -s / zig fmt / rustfmt / clang-format)
        if (self.format_on_save) {
            self.syncLspChanges();
            const fmt_res = format_mod.formatBuffer(
                self.allocator,
                self.io,
                &self.lsp,
                slot.hl.lang_id,
                slot.abs_path,
                &slot.buf,
                self.vim.cursor,
            ) catch format_mod.FormatOutcome{ .cursor = self.vim.cursor };
            self.vim.cursor = fmt_res.cursor;
            did_format = fmt_res.changed;
        }

        if (did_imports or did_format) {
            self.vim.clampCursor(&slot.buf);
            self.vim.updateDesiredCol(&slot.buf);
            self.ensureCursorVisible();
            self.syncLspChanges();
        }

        var file = std.Io.Dir.cwd().createFile(self.io, path, .{ .truncate = true }) catch |err| {
            self.setMessage(true, "Write failed: {s}", .{@errorName(err)});
            return;
        };
        defer file.close(self.io);

        try file.writeStreamingAll(self.io, slot.buf.beforeGap());
        try file.writeStreamingAll(self.io, slot.buf.afterGap());
        slot.buf.dirty = false;

        if (slot.abs_path) |ap| {
            self.lsp.didSave(ap) catch {};
        }
        if (self.git.isRepo()) {
            self.git.refreshStatus();
            self.refreshBufferGitBase(slot);
        }

        const suffix: []const u8 = if (did_imports and did_format)
            " (imports + formatted)"
        else if (did_imports)
            " (imports organized)"
        else if (did_format)
            " (formatted)"
        else
            "";
        self.setMessage(false, "\"{s}\" {d}L, {d}B written{s}", .{
            path,
            slot.buf.lineCount(),
            slot.buf.len(),
            suffix,
        });
    }

    fn formatCurrentBuffer(self: *Editor) !void {
        const slot = self.currentSlot();
        self.syncLspChanges();
        const res = try format_mod.formatBuffer(
            self.allocator,
            self.io,
            &self.lsp,
            slot.hl.lang_id,
            slot.abs_path,
            &slot.buf,
            self.vim.cursor,
        );
        self.vim.cursor = res.cursor;
        self.vim.clampCursor(&slot.buf);
        self.vim.updateDesiredCol(&slot.buf);
        self.ensureCursorVisible();
        if (res.changed) {
            self.setMessage(false, "Formatted buffer ({s})", .{res.backend});
        } else {
            self.setMessage(false, "Already formatted", .{});
        }
    }

    fn organizeCurrentImports(self: *Editor) !void {
        const slot = self.currentSlot();
        self.syncLspChanges();
        const res = try format_mod.organizeImports(
            self.allocator,
            self.io,
            &self.lsp,
            slot.hl.lang_id,
            slot.abs_path,
            &slot.buf,
            self.vim.cursor,
        );
        self.vim.cursor = res.cursor;
        self.vim.clampCursor(&slot.buf);
        self.vim.updateDesiredCol(&slot.buf);
        self.ensureCursorVisible();
        if (res.changed) {
            self.setMessage(false, "Organized imports ({s})", .{res.backend});
        } else {
            self.setMessage(false, "Imports already organized", .{});
        }
    }

    fn ensureLspForCurrent(self: *Editor) !void {
        const slot = self.currentSlot();
        const lang = slot.hl.lang_id;
        if (lsp_mod.LspClient.serverCommand(lang) == null) return;

        const root = if (slot.abs_path) |ap|
            try lsp_mod.findProjectRoot(self.allocator, self.io, lang, ap, self.cwd_path)
        else
            try self.allocator.dupe(u8, self.cwd_path);
        defer self.allocator.free(root);

        const desired_root_uri = try lsp_mod.pathToUri(self.allocator, root);
        defer self.allocator.free(desired_root_uri);

        const root_changed = !std.mem.eql(u8, self.lsp.root_uri, desired_root_uri);
        if (!self.lsp.isRunning() or self.lsp.lang != lang or root_changed) {
            // Reset lsp_opened flags if restarting server
            for (self.buffers.items) |*b| b.lsp_opened = false;
            const started = try self.lsp.start(lang, root);
            if (!started) return;
        }
        if (self.lsp.initialized and !slot.lsp_opened) {
            try self.syncLspOpen(slot);
        }
    }

    fn syncLspOpen(self: *Editor, slot: *BufferSlot) !void {
        const ap = slot.abs_path orelse return;
        const text = try slot.buf.toOwnedSlice(self.allocator);
        defer self.allocator.free(text);
        try self.lsp.didOpen(ap, slot.hl.lang_id, slot.buf.version, text);
        slot.lsp_opened = true;
        slot.lsp_synced_version = slot.buf.version;
    }

    fn syncLspChanges(self: *Editor) void {
        if (!self.lsp.isRunning() or !self.lsp.initialized) return;
        const slot = self.currentSlot();
        const ap = slot.abs_path orelse return;
        if (!slot.lsp_opened) {
            self.syncLspOpen(slot) catch {};
            return;
        }
        if (slot.lsp_synced_version != slot.buf.version) {
            const text = slot.buf.toOwnedSlice(self.allocator) catch return;
            defer self.allocator.free(text);
            self.lsp.didChange(ap, slot.buf.version, text) catch {};
            slot.lsp_synced_version = slot.buf.version;
        }
    }

    fn updateWindowTitle(self: *Editor) void {
        var tbuf: [160]u8 = undefined;
        const t = std.fmt.bufPrint(&tbuf, "cim — {s}", .{self.currentSlot().displayName()}) catch "cim";
        terminal.Terminal.setTitle(t);
    }

    fn pushJump(self: *Editor, buf_idx: usize, offset: usize) !void {
        if (self.jumps.items.len > 0) {
            const last = self.jumps.items[self.jumps.items.len - 1];
            if (last.buf_idx == buf_idx and last.offset == offset) return;
        }
        self.jumps.items.len = @min(self.jump_idx, self.jumps.items.len);
        try self.jumps.append(self.allocator, .{ .buf_idx = buf_idx, .offset = offset });
        self.jump_idx = self.jumps.items.len;
    }

    // -------------------------------------------------------------------------
    // Main Event Loop
    // -------------------------------------------------------------------------

    pub fn run(self: *Editor, term: *terminal.Terminal) !void {
        self.win_xpixel = term.size.xpixel;
        self.win_ypixel = term.size.ypixel;
        self.updateWindowTitle();
        try self.render();

        var read_buf: [4096]u8 = undefined;
        while (self.running) {
            var fds: [3]posix.pollfd = undefined;
            var nfds: usize = 0;

            fds[nfds] = .{ .fd = term.tty_fd, .events = posix.POLL.IN, .revents = 0 };
            nfds += 1;

            fds[nfds] = .{ .fd = term.winch_rd, .events = posix.POLL.IN, .revents = 0 };
            nfds += 1;

            const lsp_fd = self.lsp.pollFd();
            if (lsp_fd) |lfd| {
                fds[nfds] = .{ .fd = lfd, .events = posix.POLL.IN, .revents = 0 };
                nfds += 1;
            }

            const ready = posix.poll(fds[0..nfds], 50) catch 0;
            var need_render = false;

            if (ready > 0) {
                // 1. Handle terminal resize (SIGWINCH)
                if ((fds[1].revents & posix.POLL.IN) != 0) {
                    const sz = term.refreshSize();
                    self.win_xpixel = sz.xpixel;
                    self.win_ypixel = sz.ypixel;
                    self.active_gfx_id = 0;
                    self.active_gfx_rect = null;
                    try self.renderer.resize(sz.rows, sz.cols);
                    need_render = true;
                }

                // 2. Handle TTY input (drain all pending bytes before rendering -> zero input lag!)
                if ((fds[0].revents & posix.POLL.IN) != 0) {
                    const n = std.c.read(term.tty_fd, &read_buf, read_buf.len);
                    if (n > 0) {
                        try self.parser.feed(read_buf[0..@intCast(n)]);
                        while (try self.parser.next()) |ev| {
                            try self.handleInputEvent(ev);
                            need_render = true;
                        }
                    }
                }

                // 3. Handle asynchronous LSP server messages
                if (lsp_fd != null and nfds >= 3 and (fds[2].revents & (posix.POLL.IN | posix.POLL.HUP)) != 0) {
                    try self.lsp.pump();
                    if (self.lsp.events.items.len > 0) {
                        try self.drainLspEvents();
                        need_render = true;
                    }
                }
            }

            // Sync LSP edits if buffer changed
            self.syncLspChanges();

            if (need_render and self.running) {
                try self.render();
            }
        }
    }

    fn drainLspEvents(self: *Editor) !void {
        for (self.lsp.events.items) |*ev| {
            switch (ev.*) {
                .initialized => {
                    self.setMessage(false, "LSP initialized ({s})", .{self.lsp.lang.displayName()});
                    try self.syncLspOpen(self.currentSlot());
                },
                .diagnostics_updated => {},
                .definition => |loc| {
                    try self.openFile(loc.file_path, loc.line + 1, loc.col + 1);
                },
                .references => |*locs| {
                    self.quickfix.clear();
                    try self.quickfix.setTitle("LSP References");
                    for (locs.items) |loc| {
                        try self.quickfix.addEntry(loc.file_path, loc.line + 1, loc.col + 1, "reference", .info);
                    }
                    if (self.quickfix.entries.items.len > 0) {
                        try self.openMinibuffer(.quickfix);
                    } else {
                        self.setMessage(false, "LSP: no references found", .{});
                    }
                },
                .hover => |txt| {
                    self.clearHover();
                    self.hover_text = try self.allocator.dupe(u8, txt);
                },
                .completion => |*items| {
                    self.clearCompletions();
                    for (items.items) |it| {
                        try self.completions.append(self.allocator, .{
                            .label = try self.allocator.dupe(u8, it.label),
                            .insert_text = try self.allocator.dupe(u8, it.insert_text),
                            .detail = try self.allocator.dupe(u8, it.detail),
                        });
                    }
                    if (self.completions.items.len > 0) {
                        self.comp_active = true;
                        self.comp_selected = 0;
                    }
                },
                .text_edits => |*edits| {
                    if (edits.items.len > 0) {
                        const slot = self.currentSlot();
                        self.vim.cursor = try lsp_mod.applyTextEdits(self.allocator, &slot.buf, edits.items, self.vim.cursor);
                        self.vim.clampCursor(&slot.buf);
                    }
                },
            }
            lsp_mod.LspClient.freeEvent(self.allocator, ev);
        }
        self.lsp.events.clearRetainingCapacity();
    }

    // -------------------------------------------------------------------------
    // Input Event Dispatch
    // -------------------------------------------------------------------------

    fn handleInputEvent(self: *Editor, ev: terminal.InputEvent) !void {
        switch (ev) {
            .resize, .focus_in, .focus_out => {},
            .paste => |bytes| {
                if (self.minibuffer.isActive()) {
                    for (bytes) |b| {
                        if (b == '\n' or b == '\r') break;
                        try self.minibuffer.input.insert(self.allocator, self.minibuffer.cursor, b);
                        self.minibuffer.cursor += 1;
                    }
                    try self.refreshMinibufferCandidates();
                } else {
                    const slot = self.currentSlot();
                    try self.vim.pasteAtAllCursors(&slot.buf, bytes);
                    self.ensureCursorVisible();
                }
            },
            .mouse => |m| try self.handleMouse(m),
            .key => |k| try self.handleKey(k),
        }
    }

    fn handleMouse(self: *Editor, m: terminal.MouseEvent) !void {
        const slot = self.currentSlot();
        switch (m.kind) {
            .scroll_up => {
                slot.scroll_row -|= 3;
            },
            .scroll_down => {
                const max_s = slot.buf.lineCount() -| 1;
                slot.scroll_row = @min(slot.scroll_row + 3, max_s);
            },
            .press => {
                if (m.button == 0 and !self.minibuffer.isActive()) {
                    const layout = self.computeLayout();
                    if (m.row < layout.editor_rows) {
                        const target_line = @min(slot.scroll_row + m.row, slot.buf.lineCount() - 1);
                        const vcol: usize = if (m.col >= layout.gutter_width)
                            @as(usize, m.col - layout.gutter_width) + slot.scroll_col
                        else
                            0;
                        const click_pos = vim_mod.clampPosForMode(&slot.buf, slot.buf.displayColToByte(target_line, vcol), self.vim.mode);
                        if (m.mods.ctrl) {
                            const added = try self.vim.toggleExtraCursor(&slot.buf, click_pos, true);
                            const total = self.vim.uniqueCursorCount();
                            if (self.vim.hasExtraCursors()) {
                                self.setMessage(false, "Multicursor: {d} cursors ({s})", .{ total, if (added) "added" else "removed" });
                            } else {
                                self.setMessage(false, "Multicursor cleared", .{});
                            }
                        } else {
                            self.vim.cursor = click_pos;
                            self.vim.clampCursor(&slot.buf);
                            self.vim.updateDesiredCol(&slot.buf);
                        }
                    }
                }
            },
            else => {},
        }
    }

    fn handleKey(self: *Editor, key: terminal.KeyEvent) !void {
        // Dismiss or zoom active inline Kitty image preview
        if (self.preview_image) |*pm| {
            if (key.isChar('+') or key.isChar('=')) {
                pm.zoom_pct = @min(pm.zoom_pct + 25, 400);
                return;
            }
            if (key.isChar('_')) {
                pm.zoom_pct = @max(pm.zoom_pct -| 25, 25);
                return;
            }
            if (key.isChar('0')) {
                pm.zoom_pct = 100;
                return;
            }
            self.clearPreviewImage();
            if (key.code == .escape or key.isChar('q')) return;
        }

        // Dismiss hover popup on any key
        if (self.hover_text != null) {
            self.clearHover();
            if (key.code == .escape or key.isChar('q')) return;
        }

        // 0. Interactive `:s/.../.../c` Confirmation Prompt
        if (self.sub_confirm != null) {
            try self.handleSubConfirmKey(key);
            return;
        }

        // 1. Active LSP Completion Popup (in Insert mode)
        if (self.comp_active and self.vim.mode == .insert) {
            if (key.code == .escape) {
                self.clearCompletions();
                return;
            }
            if (key.isCtrl('n') or key.code == .down or key.code == .tab) {
                self.comp_selected = (self.comp_selected + 1) % self.completions.items.len;
                return;
            }
            if (key.isCtrl('p') or key.code == .up) {
                self.comp_selected = if (self.comp_selected == 0) self.completions.items.len - 1 else self.comp_selected - 1;
                return;
            }
            if (key.code == .enter) {
                try self.acceptCompletion();
                return;
            }
            self.clearCompletions();
        }

        // 2. Emacs-style Minibuffer
        if (self.minibuffer.isActive()) {
            try self.handleMinibufferKey(key);
            return;
        }

        // 3. Core Vim Modal Engine
        self.clearMessage();
        const slot = self.currentSlot();
        if (slot.image) |*im| {
            if (self.vim.mode == .normal and self.vim.prefix == .none and self.vim.operator == .none and self.vim.count == 0) {
                if (key.isChar('+') or key.isChar('=')) {
                    im.zoom_pct = @min(im.zoom_pct + 25, 400);
                    self.setMessage(false, "Image zoom: {d}%", .{im.zoom_pct});
                    return;
                }
                if (key.isChar('_')) {
                    im.zoom_pct = @max(im.zoom_pct -| 25, 25);
                    self.setMessage(false, "Image zoom: {d}%", .{im.zoom_pct});
                    return;
                }
                if (key.isChar('0')) {
                    im.zoom_pct = 100;
                    self.setMessage(false, "Image zoom: 100% (fit)", .{});
                    return;
                }
            }
        }
        if (key.code == .escape and self.vim.mode == .normal and self.vim.operator == .none and self.vim.prefix == .none) {
            self.search_hl_active = false;
        }
        const layout = self.computeLayout();
        self.vim.viewport_top_line = slot.scroll_row;
        self.vim.viewport_rows = layout.editor_rows;

        const action = try self.vim.handleKey(&slot.buf, &slot.hl, key);
        try self.handleVimAction(action);
        self.ensureCursorVisible();
    }

    fn jumpToQuickfixCurrent(self: *Editor) !void {
        const entry = self.quickfix.currentEntry() orelse return;
        const fname = try self.allocator.dupe(u8, entry.filename);
        defer self.allocator.free(fname);
        const lnum = entry.lnum;
        const col = entry.col;
        try self.openFile(fname, lnum, col);
        self.setMessage(false, "({d}/{d}) {s}", .{
            self.quickfix.current + 1,
            self.quickfix.entries.items.len,
            entry.text,
        });
    }

    fn acceptCompletion(self: *Editor) !void {
        if (self.comp_selected >= self.completions.items.len) return;
        const text = try self.allocator.dupe(u8, self.completions.items[self.comp_selected].insert_text);
        defer self.allocator.free(text);
        self.clearCompletions();

        const slot = self.currentSlot();
        // Replace word prefix before cursor
        var start = self.vim.cursor;
        while (start > 0 and vim_mod.isWordChar(slot.buf.byteAt(start - 1))) start -= 1;
        if (self.vim.cursor > start) {
            try slot.buf.delete(start, self.vim.cursor - start, self.vim.cursor);
        }
        try slot.buf.insert(start, text, start);
        self.vim.cursor = start + text.len;
    }

    // -------------------------------------------------------------------------
    // VimAction Dispatch
    // -------------------------------------------------------------------------

    fn handleVimAction(self: *Editor, action: vim_mod.VimAction) !void {
        const slot = self.currentSlot();
        const layout = self.computeLayout();
        switch (action) {
            .none => {},
            .open_minibuffer => |kind| {
                const prefill_vis = (kind == .ex_command and self.vim.last_visual_start_line != null);
                try self.openMinibuffer(kind);
                if (prefill_vis) {
                    try self.minibuffer.input.appendSlice(self.allocator, "'<,'>");
                    self.minibuffer.cursor = self.minibuffer.input.items.len;
                }
            },
            .save => try self.saveCurrentBuffer(),
            .quit => {
                if (slot.buf.dirty) {
                    self.setMessage(true, "No write since last change (use :q! to override)", .{});
                } else {
                    self.running = false;
                }
            },
            .yank_osc52 => |text| {
                terminal.Terminal.copyOsc52(self.allocator, text) catch {};
                self.setMessage(false, "Yanked {d}B to clipboard (OSC 52)", .{text.len});
            },
            .center_cursor => self.centerViewport(),
            .top_cursor => {
                slot.scroll_row = slot.buf.byteToLine(self.vim.cursor);
            },
            .bottom_cursor => {
                const line = slot.buf.byteToLine(self.vim.cursor);
                slot.scroll_row = line -| (layout.editor_rows -| 1);
            },
            .scroll_lines => |delta| {
                if (delta > 0) {
                    slot.scroll_row = @min(slot.scroll_row + @as(usize, @intCast(delta)), slot.buf.lineCount() -| 1);
                } else {
                    slot.scroll_row -|= @as(usize, @intCast(-delta));
                }
            },
            .scroll_half_page => |n| {
                const half: isize = @intCast(@max(layout.editor_rows / 2, 1));
                const shift = half * n;
                self.scrollAndMoveCursor(shift);
            },
            .scroll_full_page => |n| {
                const page: isize = @intCast(@max(layout.editor_rows -| 2, 1));
                self.scrollAndMoveCursor(page * n);
            },
            .quickfix_next => {
                if (self.quickfix.next() != null) {
                    try self.jumpToQuickfixCurrent();
                } else {
                    self.setMessage(true, "Quickfix list is empty", .{});
                }
            },
            .quickfix_prev => {
                if (self.quickfix.prev() != null) {
                    try self.jumpToQuickfixCurrent();
                } else {
                    self.setMessage(true, "Quickfix list is empty", .{});
                }
            },
            .lsp_definition => {
                if (!self.lsp.isRunning()) {
                    self.setMessage(true, "No LSP server running for {s}", .{slot.hl.lang_id.displayName()});
                    return;
                }
                if (slot.abs_path) |ap| {
                    const pt = slot.buf.byteToPoint(self.vim.cursor);
                    try self.lsp.requestDefinition(ap, pt.row, pt.col);
                }
            },
            .lsp_references => {
                if (!self.lsp.isRunning()) {
                    self.setMessage(true, "No LSP server running for {s}", .{slot.hl.lang_id.displayName()});
                    return;
                }
                if (slot.abs_path) |ap| {
                    const pt = slot.buf.byteToPoint(self.vim.cursor);
                    try self.lsp.requestReferences(ap, pt.row, pt.col);
                }
            },
            .lsp_hover => {
                // If cursor is on an image path (e.g. Markdown `![alt](img.png)`), preview via Kitty Graphics!
                if (try self.tryPreviewImageUnderCursor()) return;
                if (!self.lsp.isRunning()) {
                    self.setMessage(false, "LSP not active (install {s})", .{
                        if (lsp_mod.LspClient.serverCommand(slot.hl.lang_id)) |cmd| cmd[0] else "language server",
                    });
                    return;
                }
                if (slot.abs_path) |ap| {
                    const pt = slot.buf.byteToPoint(self.vim.cursor);
                    try self.lsp.requestHover(ap, pt.row, pt.col);
                }
            },
            .lsp_completion => {
                if (self.lsp.isRunning()) {
                    if (slot.abs_path) |ap| {
                        const pt = slot.buf.byteToPoint(self.vim.cursor);
                        try self.lsp.requestCompletion(ap, pt.row, pt.col);
                    }
                }
            },
            .diag_next => self.jumpDiagnostic(true),
            .diag_prev => self.jumpDiagnostic(false),
            .search_next => |rev| {
                const backward = if (rev) !self.last_search_backward else self.last_search_backward;
                self.performSearch(self.last_search.items, backward, true, false);
            },
            .search_word => |backward| {
                var wbuf: [128]u8 = undefined;
                const w = vim_mod.wordUnderCursor(&slot.buf, self.vim.cursor, &wbuf);
                if (w.len > 0) {
                    const pat = try regex_mod.escapeWordRegex(self.allocator, w);
                    defer self.allocator.free(pat);
                    self.last_search.clearRetainingCapacity();
                    try self.last_search.appendSlice(self.allocator, pat);
                    self.last_search_backward = backward;
                    self.performSearch(self.last_search.items, backward, true, false);
                }
            },
            .jump_back => {
                if (self.jump_idx > 0) {
                    self.jump_idx -= 1;
                    const spot = self.jumps.items[self.jump_idx];
                    if (spot.buf_idx < self.buffers.items.len) {
                        if (self.active_buf != spot.buf_idx) self.vim.clearExtraCursors(false);
                        self.active_buf = spot.buf_idx;
                        self.vim.cursor = @min(spot.offset, self.currentSlot().buf.len());
                        self.centerViewport();
                    }
                }
            },
            .jump_forward => {
                if (self.jump_idx + 1 < self.jumps.items.len) {
                    self.jump_idx += 1;
                    const spot = self.jumps.items[self.jump_idx];
                    if (spot.buf_idx < self.buffers.items.len) {
                        if (self.active_buf != spot.buf_idx) self.vim.clearExtraCursors(false);
                        self.active_buf = spot.buf_idx;
                        self.vim.cursor = @min(spot.offset, self.currentSlot().buf.len());
                        self.centerViewport();
                    }
                }
            },
            .record_jump => try self.pushJump(self.active_buf, self.vim.cursor),
            .oil_parent => {
                if (slot.oil) |*o| {
                    const parent = std.fs.path.dirname(o.dir_path) orelse o.dir_path;
                    const base = std.fs.path.basename(o.dir_path);
                    const focus = if (base.len > 0)
                        try std.fmt.allocPrint(self.allocator, "{s}/", .{base})
                    else
                        null;
                    defer if (focus) |f| self.allocator.free(f);
                    const parent_copy = try self.allocator.dupe(u8, parent);
                    defer self.allocator.free(parent_copy);
                    try self.openDirectory(parent_copy, focus);
                } else if (slot.abs_path) |ap| {
                    const parent = std.fs.path.dirname(ap) orelse self.cwd_path;
                    const base = std.fs.path.basename(ap);
                    const parent_copy = try self.allocator.dupe(u8, parent);
                    defer self.allocator.free(parent_copy);
                    const base_copy = try self.allocator.dupe(u8, base);
                    defer self.allocator.free(base_copy);
                    try self.openDirectory(parent_copy, base_copy);
                } else {
                    try self.openDirectory(self.cwd_path, null);
                }
            },
            .oil_select => {
                if (slot.oil) |*o| {
                    const row = slot.buf.byteToLine(self.vim.cursor);
                    const line_bytes = try slot.buf.lineSlice(row, &self.line_scratch);
                    const entry = std.mem.trim(u8, line_bytes, " \t\r");
                    if (entry.len == 0) return;

                    if (std.mem.eql(u8, entry, "../")) {
                        const parent = std.fs.path.dirname(o.dir_path) orelse o.dir_path;
                        const base = std.fs.path.basename(o.dir_path);
                        const focus = if (base.len > 0)
                            try std.fmt.allocPrint(self.allocator, "{s}/", .{base})
                        else
                            null;
                        defer if (focus) |f| self.allocator.free(f);
                        const parent_copy = try self.allocator.dupe(u8, parent);
                        defer self.allocator.free(parent_copy);
                        try self.openDirectory(parent_copy, focus);
                    } else {
                        const clean = if (entry.len > 1 and entry[entry.len - 1] == '/') entry[0 .. entry.len - 1] else entry;
                        const target = try std.fs.path.join(self.allocator, &.{ o.dir_path, clean });
                        defer self.allocator.free(target);
                        try self.openFile(target, null, null);
                    }
                }
            },
            .oil_toggle_hidden => {
                if (slot.oil) |*o| {
                    o.show_hidden = !o.show_hidden;
                    try self.refreshOilBuffer(slot);
                    self.setMessage(false, "oil: hidden files {s}", .{if (o.show_hidden) "shown" else "hidden"});
                }
            },
            .grapple_toggle => try self.toggleGrappleCurrent(),
            .grapple_select => |idx| try self.grappleHopToIndex(idx),
            .grapple_next => {
                const cur_ap = if (slot.oil == null) slot.abs_path else null;
                if (self.grapple.nextIndex(cur_ap)) |idx| {
                    try self.grappleHopToIndex(idx);
                } else {
                    self.setMessage(false, "Grapple list is empty (Space m to grapple a file)", .{});
                }
            },
            .grapple_prev => {
                const cur_ap = if (slot.oil == null) slot.abs_path else null;
                if (self.grapple.prevIndex(cur_ap)) |idx| {
                    try self.grappleHopToIndex(idx);
                } else {
                    self.setMessage(false, "Grapple list is empty (Space m to grapple a file)", .{});
                }
            },
            .git_stage_file => self.stageCurrentFile(),
            .git_unstage_file => self.unstageCurrentFile(),
            .git_blame => self.blameCurrentLine(),
            .git_reset_hunk => try self.resetCurrentHunk(),
            .git_hunk_next => try self.jumpGitHunk(true),
            .git_hunk_prev => try self.jumpGitHunk(false),
            .git_conflict_next => try self.jumpGitConflict(true),
            .git_conflict_prev => try self.jumpGitConflict(false),
            .git_conflict_resolve => |choice| try self.resolveConflictAtCursor(choice),
            .mc_add_search_matches => |req_count| {
                try self.spawnSearchMulticursors(req_count);
            },
            .clear_search_hl => {
                self.search_hl_active = false;
            },
            .message => |msg| self.setMessage(false, "{s}", .{msg}),
        }
    }

    fn refreshBufferGitBase(self: *Editor, slot: *BufferSlot) void {
        if (slot.git_head_text) |h| {
            self.allocator.free(h);
            slot.git_head_text = null;
        }
        if (slot.git_index_text) |idx| {
            self.allocator.free(idx);
            slot.git_index_text = null;
        }
        slot.git_computed_version = std.math.maxInt(u64);
        if (!self.git.isRepo() or slot.oil != null) return;
        const ap = slot.abs_path orelse return;
        slot.git_head_text = self.git.showFileAtRef(ap, "HEAD:");
        slot.git_index_text = self.git.showFileAtRef(ap, ":");
    }

    fn refreshAllOpenBuffersGit(self: *Editor) void {
        self.git.refreshStatus();
        for (self.buffers.items) |*slot| {
            self.refreshBufferGitBase(slot);
        }
    }

    fn reloadCleanOpenBuffers(self: *Editor) void {
        for (self.buffers.items) |*slot| {
            if (slot.oil != null or slot.buf.dirty) continue;
            const ap = slot.abs_path orelse continue;
            const content = std.Io.Dir.cwd().readFileAlloc(self.io, ap, self.allocator, .limited(256 * 1024 * 1024)) catch continue;
            defer self.allocator.free(content);
            self.resetBufferText(&slot.buf, content) catch continue;
            slot.hl.update(&slot.buf);
        }
        self.vim.clampAllCursors(&self.currentSlot().buf);
    }

    fn ensureBufferGitComputed(self: *Editor, slot: *BufferSlot) !void {
        if (slot.oil != null) {
            slot.git_marks.clearRetainingCapacity();
            slot.git_hunks.clearRetainingCapacity();
            slot.git_conflicts.clearRetainingCapacity();
            return;
        }
        if (slot.git_computed_version == slot.buf.version) return;

        try git_mod.findConflicts(self.allocator, &slot.buf, &slot.git_conflicts);
        if (self.git.isRepo() and slot.abs_path != null and self.git.relativePath(slot.abs_path.?) != null) {
            const live = try slot.buf.toOwnedSlice(self.allocator);
            defer self.allocator.free(live);
            try git_mod.computeBufferMarks(
                self.allocator,
                slot.git_head_text,
                slot.git_index_text,
                live,
                slot.buf.lineCount(),
                slot.git_conflicts.items,
                &slot.git_marks,
                &slot.git_hunks,
            );
        } else if (slot.git_conflicts.items.len > 0) {
            // Even outside a git repo, highlight conflict markers if present
            try git_mod.computeBufferMarks(
                self.allocator,
                "",
                "",
                "",
                slot.buf.lineCount(),
                slot.git_conflicts.items,
                &slot.git_marks,
                &slot.git_hunks,
            );
        } else {
            slot.git_marks.clearRetainingCapacity();
            slot.git_hunks.clearRetainingCapacity();
        }
        slot.git_computed_version = slot.buf.version;
    }

    fn stageCurrentFile(self: *Editor) void {
        if (!self.git.isRepo()) {
            self.setMessage(true, "Not inside a git repository", .{});
            return;
        }
        const slot = self.currentSlot();
        const ap = slot.abs_path orelse {
            self.setMessage(true, "Buffer has no file path", .{});
            return;
        };
        const rel = self.git.relativePath(ap) orelse {
            self.setMessage(true, "File is outside git repository", .{});
            return;
        };
        if (slot.buf.dirty) {
            self.saveCurrentBuffer() catch {};
        }
        if (self.git.stageFile(rel)) {
            self.refreshBufferGitBase(slot);
            self.setMessage(false, "Git: staged {s}", .{rel});
        } else {
            self.setMessage(true, "Git: failed to stage {s}", .{rel});
        }
    }

    fn unstageCurrentFile(self: *Editor) void {
        if (!self.git.isRepo()) {
            self.setMessage(true, "Not inside a git repository", .{});
            return;
        }
        const slot = self.currentSlot();
        const ap = slot.abs_path orelse {
            self.setMessage(true, "Buffer has no file path", .{});
            return;
        };
        const rel = self.git.relativePath(ap) orelse {
            self.setMessage(true, "File is outside git repository", .{});
            return;
        };
        if (self.git.unstageFile(rel)) {
            self.refreshBufferGitBase(slot);
            self.setMessage(false, "Git: unstaged {s}", .{rel});
        } else {
            self.setMessage(true, "Git: failed to unstage {s}", .{rel});
        }
    }

    fn blameCurrentLine(self: *Editor) void {
        if (!self.git.isRepo()) {
            self.setMessage(true, "Not inside a git repository", .{});
            return;
        }
        const slot = self.currentSlot();
        const ap = slot.abs_path orelse return;
        const line_1 = slot.buf.byteToLine(self.vim.cursor) + 1;
        var bbuf: [220]u8 = undefined;
        if (self.git.blameLine(ap, line_1, &bbuf)) |info| {
            self.setMessage(false, "Blame L{d}: {s}", .{ line_1, info });
        } else {
            self.setMessage(false, "Git blame unavailable for this line", .{});
        }
    }

    fn resetCurrentHunk(self: *Editor) !void {
        const slot = self.currentSlot();
        try self.ensureBufferGitComputed(slot);
        const base = slot.git_index_text orelse slot.git_head_text orelse {
            self.setMessage(true, "No git base version for this file", .{});
            return;
        };
        const cur_line = slot.buf.byteToLine(self.vim.cursor);
        if (try git_mod.resetHunkAtLine(self.allocator, &slot.buf, base, slot.git_hunks.items, cur_line)) {
            self.vim.clampAllCursors(&slot.buf);
            self.vim.updateDesiredCol(&slot.buf);
            self.setMessage(false, "Git: hunk reset (u to undo)", .{});
        } else {
            self.setMessage(false, "No git hunk at cursor", .{});
        }
    }

    fn jumpGitHunk(self: *Editor, forward: bool) !void {
        const slot = self.currentSlot();
        try self.ensureBufferGitComputed(slot);
        if (slot.git_hunks.items.len == 0) {
            self.setMessage(false, "No git hunks in buffer", .{});
            return;
        }
        const cur_line = slot.buf.byteToLine(self.vim.cursor);
        var chosen: usize = 0;
        if (forward) {
            chosen = 0;
            for (slot.git_hunks.items, 0..) |h, i| {
                if (h.new_start > cur_line) {
                    chosen = i;
                    break;
                }
            }
        } else {
            chosen = slot.git_hunks.items.len - 1;
            var i = slot.git_hunks.items.len;
            while (i > 0) {
                i -= 1;
                if (slot.git_hunks.items[i].new_start < cur_line) {
                    chosen = i;
                    break;
                }
            }
        }
        const target_line = @min(slot.git_hunks.items[chosen].new_start, slot.buf.lineCount() -| 1);
        self.vim.cursor = vim_mod.firstNonBlank(&slot.buf, target_line);
        self.vim.updateDesiredCol(&slot.buf);
        self.centerViewport();
        self.setMessage(false, "Git hunk ({d}/{d})", .{ chosen + 1, slot.git_hunks.items.len });
    }

    fn jumpGitConflict(self: *Editor, forward: bool) !void {
        const slot = self.currentSlot();
        try self.ensureBufferGitComputed(slot);
        if (slot.git_conflicts.items.len == 0) {
            self.setMessage(false, "No merge conflicts in buffer", .{});
            return;
        }
        const cur_line = slot.buf.byteToLine(self.vim.cursor);
        var chosen: usize = 0;
        if (forward) {
            chosen = 0;
            for (slot.git_conflicts.items, 0..) |c, i| {
                if (c.start_line > cur_line) {
                    chosen = i;
                    break;
                }
            }
        } else {
            chosen = slot.git_conflicts.items.len - 1;
            var i = slot.git_conflicts.items.len;
            while (i > 0) {
                i -= 1;
                if (slot.git_conflicts.items[i].start_line < cur_line) {
                    chosen = i;
                    break;
                }
            }
        }
        const blk = slot.git_conflicts.items[chosen];
        self.vim.cursor = slot.buf.lineStart(blk.start_line);
        self.vim.updateDesiredCol(&slot.buf);
        self.centerViewport();
        self.setMessage(false, "Conflict ({d}/{d}): {s} vs {s}  [Space co:ours · ct:theirs · cb:both · c0:none · cc:menu]", .{
            chosen + 1,
            slot.git_conflicts.items.len,
            blk.oursName(),
            blk.theirsName(),
        });
    }

    fn resolveConflictAtCursor(self: *Editor, choice: git_mod.ConflictChoice) !void {
        const slot = self.currentSlot();
        try self.ensureBufferGitComputed(slot);
        const cur_line = slot.buf.byteToLine(self.vim.cursor);
        var found: ?git_mod.ConflictBlock = null;
        for (slot.git_conflicts.items) |blk| {
            if (blk.containsLine(cur_line)) {
                found = blk;
                break;
            }
        }
        const blk = found orelse {
            self.setMessage(true, "Cursor is not inside a merge conflict (use ]x to jump)", .{});
            return;
        };
        if (choice == .base and blk.base_line == null) {
            self.setMessage(true, "This conflict has no diff3 base section (|||||||)", .{});
            return;
        }
        const new_pos = try git_mod.resolveConflict(self.allocator, &slot.buf, blk, choice);
        self.vim.cursor = new_pos;
        self.vim.clampAllCursors(&slot.buf);
        self.vim.updateDesiredCol(&slot.buf);
        try self.ensureBufferGitComputed(slot);
        const label = switch (choice) {
            .ours => "Ours",
            .theirs => "Theirs",
            .both => "Both",
            .base => "Base",
            .none => "None",
        };
        if (slot.git_conflicts.items.len == 0) {
            self.setMessage(false, "Resolved ({s}) · 0 conflicts left (:w then Space Ga to stage)", .{label});
        } else {
            self.setMessage(false, "Resolved ({s}) · {d} conflict(s) remaining (]x next)", .{ label, slot.git_conflicts.items.len });
        }
    }

    fn saveCurrentGrappleCursor(self: *Editor) void {
        if (self.buffers.items.len == 0) return;
        const slot = self.currentSlot();
        if (slot.oil != null) return;
        const ap = slot.abs_path orelse return;
        const pt = slot.buf.byteToPoint(self.vim.cursor);
        const vcol = slot.buf.byteToDisplayCol(pt.row, pt.col);
        self.grapple.updateCursor(ap, @intCast(pt.row + 1), @intCast(vcol + 1));
    }

    fn toggleGrappleCurrent(self: *Editor) !void {
        const slot = self.currentSlot();
        if (slot.oil != null or slot.abs_path == null) {
            self.setMessage(true, "Cannot grapple unnamed or directory buffer", .{});
            return;
        }
        const ap = slot.abs_path.?;
        const pt = slot.buf.byteToPoint(self.vim.cursor);
        const vcol = slot.buf.byteToDisplayCol(pt.row, pt.col);
        const res = try self.grapple.toggle(ap, @intCast(pt.row + 1), @intCast(vcol + 1));
        const disp = self.grapple.displayPath(ap);
        if (res.added) {
            if (grapple_mod.slotChar(res.idx.?)) |sc| {
                self.setMessage(false, "Grappled [{c}] {s}", .{ sc, disp });
            } else {
                self.setMessage(false, "Grappled {s} ({d} total)", .{ disp, self.grapple.entries.items.len });
            }
        } else {
            self.setMessage(false, "Ungrappled {s}", .{disp});
        }
    }

    fn grappleHopToIndex(self: *Editor, idx: usize) !void {
        if (idx >= self.grapple.entries.items.len) {
            if (grapple_mod.slotChar(idx)) |sc| {
                self.setMessage(false, "Grapple: slot [{c}] is empty ({d} tagged)", .{ sc, self.grapple.entries.items.len });
            } else {
                self.setMessage(false, "Grapple: slot is empty ({d} tagged)", .{self.grapple.entries.items.len});
            }
            return;
        }
        self.saveCurrentGrappleCursor();
        const entry = self.grapple.entries.items[idx];
        const target_path = try self.allocator.dupe(u8, entry.path);
        defer self.allocator.free(target_path);
        const line = entry.line;
        const col = entry.col;
        try self.openFile(target_path, line, col);
        const disp = self.grapple.displayPath(target_path);
        if (grapple_mod.slotChar(idx)) |sc| {
            self.setMessage(false, "Grapple [{c}] {s}", .{ sc, disp });
        } else {
            self.setMessage(false, "Grapple · {s}", .{disp});
        }
    }

    fn spawnSearchMulticursors(self: *Editor, req_count: usize) !void {
        if (self.last_search.items.len == 0) {
            self.setMessage(true, "No previous search pattern (use / or * first)", .{});
            return;
        }
        const slot = self.currentSlot();

        if (self.search_regex == null) {
            self.search_regex = regex_mod.Regex.compile(self.allocator, self.last_search.items) catch |err| {
                self.setMessage(true, "Invalid regex ({s}): {s}", .{ @errorName(err), self.last_search.items });
                return;
            };
        }
        const re = &self.search_regex.?;

        var all_offsets: std.ArrayList(usize) = .empty;
        defer all_offsets.deinit(self.allocator);
        var line_matches: std.ArrayList(regex_mod.MatchSpan) = .empty;
        defer line_matches.deinit(self.allocator);

        const total_lines = slot.buf.lineCount();
        for (0..total_lines) |row| {
            const line_bytes = try slot.buf.lineSlice(row, &self.line_scratch);
            line_matches.clearRetainingCapacity();
            try re.findAllInLine(self.allocator, line_bytes, &line_matches);
            const ls = slot.buf.lineStart(row);
            for (line_matches.items) |m| {
                try all_offsets.append(self.allocator, ls + m.start);
            }
        }

        if (all_offsets.items.len == 0) {
            self.setMessage(true, "Pattern not found: {s}", .{self.last_search.items});
            return;
        }

        // Find first match at or after primary cursor
        var start_idx: usize = 0;
        for (all_offsets.items, 0..) |off, idx| {
            if (off >= self.vim.cursor) {
                start_idx = idx;
                break;
            }
        }

        // `1Q` spawns cursors on ALL matches (Neovim 0.13 `/pat<CR>1Q` workflow);
        // `[N>1]Q` spawns cursors on up to N matches starting from cursor.
        const take_n: usize = if (req_count <= 1) all_offsets.items.len else @min(req_count, all_offsets.items.len);

        self.vim.clearExtraCursors(false);
        self.vim.cursor = vim_mod.clampPosForMode(&slot.buf, all_offsets.items[start_idx], .normal);
        self.vim.updateDesiredCol(&slot.buf);

        var k: usize = 1;
        while (k < take_n) : (k += 1) {
            const idx = (start_idx + k) % all_offsets.items.len;
            const pos = vim_mod.clampPosForMode(&slot.buf, all_offsets.items[idx], .normal);
            if (pos != self.vim.cursor) {
                try self.vim.addExtraCursor(&slot.buf, pos);
            }
        }
        if (self.vim.extra_cursors.items.len > 0) {
            self.vim.follow_mode = true;
        }
        const total = self.vim.uniqueCursorCount();
        self.setMessage(false, "Multicursor: {d} cursors on /{s}/ (follow ON)", .{ total, self.last_search.items });
    }

    fn scrollAndMoveCursor(self: *Editor, delta: isize) void {
        const slot = self.currentSlot();
        const cur_line: isize = @intCast(slot.buf.byteToLine(self.vim.cursor));
        const max_line: isize = @intCast(slot.buf.lineCount() - 1);
        const new_line: usize = @intCast(std.math.clamp(cur_line + delta, 0, max_line));
        const new_scroll: usize = @intCast(std.math.clamp(@as(isize, @intCast(slot.scroll_row)) + delta, 0, max_line));
        slot.scroll_row = new_scroll;
        self.vim.cursor = vim_mod.firstNonBlank(&slot.buf, new_line);
        self.vim.updateDesiredCol(&slot.buf);
    }

    fn jumpDiagnostic(self: *Editor, forward: bool) void {
        const slot = self.currentSlot();
        const uri = slot.uri orelse return;
        const cur_line: u32 = @intCast(slot.buf.byteToLine(self.vim.cursor));

        var best: ?*const lsp_mod.Diagnostic = null;
        for (self.lsp.diagnostics.items) |*d| {
            if (!std.mem.eql(u8, d.uri, uri)) continue;
            if (forward) {
                if (d.start_line > cur_line) {
                    if (best == null or d.start_line < best.?.start_line) best = d;
                }
            } else {
                if (d.start_line < cur_line) {
                    if (best == null or d.start_line > best.?.start_line) best = d;
                }
            }
        }
        if (best) |d| {
            self.vim.cursor = slot.buf.pointToByte(.{ .row = d.start_line, .col = d.start_col });
            self.centerViewport();
            self.setMessage(d.severity == .err, "{s}", .{d.message});
        } else {
            self.setMessage(false, "No more diagnostics", .{});
        }
    }

    fn performSearch(self: *Editor, query: []const u8, backward: bool, advance: bool, incremental: bool) void {
        if (query.len == 0) {
            self.search_hl_active = false;
            return;
        }
        const slot = self.currentSlot();

        const compiled = regex_mod.Regex.compile(self.allocator, query) catch |err| {
            if (!incremental) {
                self.setMessage(true, "Invalid regex ({s}): {s}", .{ @errorName(err), query });
            }
            return;
        };

        if (self.search_regex) |*old| old.deinit();
        self.search_regex = compiled;
        self.search_hl_active = true;

        const start = if (backward)
            (if (advance) self.vim.cursor else @min(self.vim.cursor + 1, slot.buf.len()))
        else
            (if (advance) @min(self.vim.cursor + 1, slot.buf.len()) else self.vim.cursor);

        const found_opt = (if (backward)
            self.search_regex.?.findBackwardInBuffer(&slot.buf, start, &self.line_scratch)
        else
            self.search_regex.?.findForwardInBuffer(&slot.buf, start, &self.line_scratch)) catch null;

        if (found_opt) |m| {
            self.vim.cursor = m.start;
            self.vim.updateDesiredCol(&slot.buf);
            self.centerViewport();
            self.clearMessage();
        } else if (!incremental) {
            self.setMessage(true, "Pattern not found: {s}", .{query});
        }
    }

    // -------------------------------------------------------------------------
    // Emacs-style Minibuffer Integration (fff + Palette + Theme + Ex + Search)
    // -------------------------------------------------------------------------

    fn openMinibuffer(self: *Editor, kind: mb_mod.MinibufferKind) !void {
        self.clearMessage();
        if (kind == .grapple) {
            self.saveCurrentGrappleCursor();
        } else if (kind == .git_status or kind == .git_commit) {
            if (!self.git.isRepo()) {
                self.setMessage(true, "Not inside a git repository", .{});
                return;
            }
            self.git.refreshStatus();
        } else if (kind == .git_branches) {
            if (!self.git.isRepo()) {
                self.setMessage(true, "Not inside a git repository", .{});
                return;
            }
            self.git.refreshBranches();
        } else if (kind == .git_log) {
            if (!self.git.isRepo()) {
                self.setMessage(true, "Not inside a git repository", .{});
                return;
            }
            self.git.refreshLog();
        } else if (kind == .git_conflict) {
            const slot = self.currentSlot();
            try self.ensureBufferGitComputed(slot);
            const cur_line = slot.buf.byteToLine(self.vim.cursor);
            self.conflict_menu_block = null;
            for (slot.git_conflicts.items, 0..) |blk, idx| {
                if (blk.containsLine(cur_line)) {
                    self.conflict_menu_block = idx;
                    break;
                }
            }
        }
        self.minibuffer.open(kind);
        if (kind == .theme_picker) {
            self.minibuffer.saved_theme = self.theme;
        }
        try self.refreshMinibufferCandidates();
    }

    fn refreshMinibufferCandidates(self: *Editor) !void {
        switch (self.minibuffer.kind) {
            .find_file => {
                const cur = self.currentSlot().buf.file_path;
                try self.fff_finder.searchFiles(self.minibuffer.input.items, cur, 50, &self.fff_search_resp);
                try self.minibuffer.setFromFffSearch(&self.fff_search_resp);
            },
            .live_grep => {
                if (self.minibuffer.input.items.len >= 2) {
                    try self.fff_finder.liveGrep(self.minibuffer.input.items, 100, &self.fff_grep_resp);
                    try self.minibuffer.setFromFffGrep(&self.fff_grep_resp);
                } else {
                    self.minibuffer.clearCandidates();
                }
            },
            .command_palette => try self.minibuffer.refreshPalette(),
            .theme_picker => {
                try self.minibuffer.refreshThemes();
                self.previewSelectedTheme();
            },
            .switch_buffer => {
                self.minibuffer.clearCandidates();
                const q = self.minibuffer.input.items;
                for (self.buffers.items, 0..) |*slot, idx| {
                    const name = slot.displayName();
                    if (fff.fuzzyScore(q, name) != null) {
                        var dbuf: [48]u8 = undefined;
                        const det = std.fmt.bufPrint(&dbuf, "{s}{d}L ({s})", .{
                            if (slot.buf.dirty) "[+] " else "",
                            slot.buf.lineCount(),
                            slot.hl.lang_id.displayName(),
                        }) catch "";
                        try self.minibuffer.candidates.append(self.allocator, .{
                            .label = try self.allocator.dupe(u8, name),
                            .detail = try self.allocator.dupe(u8, det),
                            .payload_idx = idx,
                        });
                    }
                }
                self.minibuffer.total_matched = @intCast(self.minibuffer.candidates.items.len);
                self.minibuffer.total_indexed = @intCast(self.buffers.items.len);
            },
            .grapple => {
                self.minibuffer.clearCandidates();
                const q = self.minibuffer.input.items;
                const cur_ap = if (self.currentSlot().oil == null) self.currentSlot().abs_path else null;
                for (self.grapple.entries.items, 0..) |entry, idx| {
                    const disp = self.grapple.displayPath(entry.path);
                    const sc = grapple_mod.slotChar(idx) orelse '.';
                    var match = (fff.fuzzyScore(q, disp) != null);
                    if (!match and q.len == 1 and q[0] == sc) match = true;
                    if (match) {
                        const is_cur = if (cur_ap) |ap| std.mem.eql(u8, ap, entry.path) else false;
                        var dbuf: [48]u8 = undefined;
                        const det = std.fmt.bufPrint(&dbuf, "{d}:{d}{s}", .{
                            entry.line,
                            entry.col,
                            if (is_cur) "  (current)" else "",
                        }) catch "";
                        try self.minibuffer.candidates.append(self.allocator, .{
                            .label = try self.allocator.dupe(u8, disp),
                            .detail = try self.allocator.dupe(u8, det),
                            .badge = .{ sc, ' ' },
                            .line = entry.line,
                            .col = entry.col,
                            .payload_idx = idx,
                        });
                    }
                }
                self.minibuffer.total_matched = @intCast(self.minibuffer.candidates.items.len);
                self.minibuffer.total_indexed = @intCast(self.grapple.entries.items.len);
            },
            .quickfix => {
                self.minibuffer.clearCandidates();
                const q = self.minibuffer.input.items;
                var sel_idx: usize = 0;
                for (self.quickfix.entries.items, 0..) |e, idx| {
                    var loc_buf: [512]u8 = undefined;
                    const loc = std.fmt.bufPrint(&loc_buf, "{s}:{d}:{d}", .{ e.filename, e.lnum, e.col }) catch e.filename;
                    const matched = (fff.fuzzyScore(q, loc) != null) or (fff.fuzzyScore(q, e.text) != null);
                    if (matched) {
                        if (q.len == 0 and idx == self.quickfix.current) {
                            sel_idx = self.minibuffer.candidates.items.len;
                        }
                        try self.minibuffer.candidates.append(self.allocator, .{
                            .label = try self.allocator.dupe(u8, loc),
                            .detail = try self.allocator.dupe(u8, e.text),
                            .badge = .{ e.kind.tagChar(), ' ' },
                            .line = e.lnum,
                            .col = e.col,
                            .payload_idx = idx,
                        });
                    }
                }
                self.minibuffer.selected = sel_idx;
                self.minibuffer.total_matched = @intCast(self.minibuffer.candidates.items.len);
                self.minibuffer.total_indexed = @intCast(self.quickfix.entries.items.len);
            },
            .git_status => {
                self.minibuffer.clearCandidates();
                const q = self.minibuffer.input.items;
                for (self.git.status_entries.items, 0..) |e, idx| {
                    const st_label = e.fileState().badge();
                    if (fff.fuzzyScore(q, e.rel_path) != null or fff.fuzzyScore(q, st_label) != null) {
                        try self.minibuffer.candidates.append(self.allocator, .{
                            .label = try self.allocator.dupe(u8, e.rel_path),
                            .detail = try self.allocator.dupe(u8, st_label),
                            .badge = e.statusBadge(),
                            .payload_idx = idx,
                        });
                    }
                }
                self.minibuffer.total_matched = @intCast(self.minibuffer.candidates.items.len);
                self.minibuffer.total_indexed = @intCast(self.git.status_entries.items.len);
            },
            .git_branches => {
                self.minibuffer.clearCandidates();
                const q = self.minibuffer.input.items;
                var sel_idx: usize = 0;
                for (self.git.branches.items, 0..) |b, idx| {
                    if (fff.fuzzyScore(q, b.name) != null or fff.fuzzyScore(q, b.subject) != null) {
                        if (q.len == 0 and b.is_current) sel_idx = self.minibuffer.candidates.items.len;
                        var dbuf: [160]u8 = undefined;
                        const det = std.fmt.bufPrint(&dbuf, "{s}  {s}", .{ b.short_hash, b.subject }) catch b.short_hash;
                        try self.minibuffer.candidates.append(self.allocator, .{
                            .label = try self.allocator.dupe(u8, b.name),
                            .detail = try self.allocator.dupe(u8, det),
                            .badge = if (b.is_current) .{ '*', ' ' } else .{ ' ', ' ' },
                            .payload_idx = idx,
                        });
                    }
                }
                self.minibuffer.selected = sel_idx;
                self.minibuffer.total_matched = @intCast(self.minibuffer.candidates.items.len);
                self.minibuffer.total_indexed = @intCast(self.git.branches.items.len);
            },
            .git_log => {
                self.minibuffer.clearCandidates();
                const q = self.minibuffer.input.items;
                for (self.git.commits.items, 0..) |c, idx| {
                    var lbuf: [192]u8 = undefined;
                    const lbl = std.fmt.bufPrint(&lbuf, "{s} {s}", .{ c.hash, c.subject }) catch c.hash;
                    if (fff.fuzzyScore(q, lbl) != null or fff.fuzzyScore(q, c.author) != null) {
                        var dbuf: [128]u8 = undefined;
                        const det = std.fmt.bufPrint(&dbuf, "{s} · {s}", .{ c.author, c.rel_date }) catch c.author;
                        try self.minibuffer.candidates.append(self.allocator, .{
                            .label = try self.allocator.dupe(u8, lbl),
                            .detail = try self.allocator.dupe(u8, det),
                            .payload_idx = idx,
                        });
                    }
                }
                self.minibuffer.total_matched = @intCast(self.minibuffer.candidates.items.len);
                self.minibuffer.total_indexed = @intCast(self.git.commits.items.len);
            },
            .git_conflict => {
                self.minibuffer.clearCandidates();
                const q = self.minibuffer.input.items;
                const slot = self.currentSlot();
                if (self.conflict_menu_block) |bidx| {
                    if (bidx < slot.git_conflicts.items.len) {
                        const blk = slot.git_conflicts.items[bidx];
                        const Opt = struct { key: u8, choice_id: usize, label: []const u8, desc: []const u8 };
                        var ours_buf: [96]u8 = undefined;
                        var theirs_buf: [96]u8 = undefined;
                        const ours_l = std.fmt.bufPrint(&ours_buf, "Accept Ours ({s})", .{blk.oursName()}) catch "Accept Ours";
                        const theirs_l = std.fmt.bufPrint(&theirs_buf, "Accept Theirs ({s})", .{blk.theirsName()}) catch "Accept Theirs";
                        const opts = [_]Opt{
                            .{ .key = 'o', .choice_id = 0, .label = ours_l, .desc = "Keep current branch changes" },
                            .{ .key = 't', .choice_id = 1, .label = theirs_l, .desc = "Keep incoming branch changes" },
                            .{ .key = 'b', .choice_id = 2, .label = "Accept Both", .desc = "Keep ours followed by theirs" },
                            .{ .key = 'a', .choice_id = 3, .label = "Accept Base (diff3)", .desc = "Keep common ancestor version" },
                            .{ .key = '0', .choice_id = 4, .label = "Accept None", .desc = "Delete entire conflict block" },
                        };
                        for (opts) |opt| {
                            if (opt.choice_id == 3 and blk.base_line == null) continue;
                            var match = (fff.fuzzyScore(q, opt.label) != null or fff.fuzzyScore(q, opt.desc) != null);
                            if (!match and q.len == 1 and q[0] == opt.key) match = true;
                            if (match) {
                                try self.minibuffer.candidates.append(self.allocator, .{
                                    .label = try self.allocator.dupe(u8, opt.label),
                                    .detail = try self.allocator.dupe(u8, opt.desc),
                                    .badge = .{ opt.key, ' ' },
                                    .payload_idx = opt.choice_id,
                                });
                            }
                        }
                    }
                    self.minibuffer.total_matched = @intCast(self.minibuffer.candidates.items.len);
                    self.minibuffer.total_indexed = @intCast(self.minibuffer.candidates.items.len);
                } else {
                    for (slot.git_conflicts.items, 0..) |blk, idx| {
                        var lbuf: [160]u8 = undefined;
                        const lbl = std.fmt.bufPrint(&lbuf, "Line {d}: {s} vs {s}", .{
                            blk.start_line + 1,
                            blk.oursName(),
                            blk.theirsName(),
                        }) catch "Conflict";
                        if (fff.fuzzyScore(q, lbl) != null) {
                            var dbuf: [64]u8 = undefined;
                            const det = std.fmt.bufPrint(&dbuf, "L{d}..L{d}{s}", .{
                                blk.start_line + 1,
                                blk.end_line + 1,
                                if (blk.base_line != null) " (diff3)" else "",
                            }) catch "";
                            try self.minibuffer.candidates.append(self.allocator, .{
                                .label = try self.allocator.dupe(u8, lbl),
                                .detail = try self.allocator.dupe(u8, det),
                                .badge = .{ '!', ' ' },
                                .payload_idx = idx,
                            });
                        }
                    }
                    self.minibuffer.total_matched = @intCast(self.minibuffer.candidates.items.len);
                    self.minibuffer.total_indexed = @intCast(slot.git_conflicts.items.len);
                }
            },
            .git_commit => {},
            .search_forward => {
                if (self.minibuffer.input.items.len > 0) {
                    self.performSearch(self.minibuffer.input.items, false, false, true);
                } else {
                    self.search_hl_active = false;
                }
            },
            .search_backward => {
                if (self.minibuffer.input.items.len > 0) {
                    self.performSearch(self.minibuffer.input.items, true, false, true);
                } else {
                    self.search_hl_active = false;
                }
            },
            .ex_command, .inactive => {},
        }
    }

    fn previewSelectedTheme(self: *Editor) void {
        if (self.minibuffer.kind != .theme_picker) return;
        if (self.minibuffer.candidates.items.len == 0) return;
        const idx = @min(self.minibuffer.selected, self.minibuffer.candidates.items.len - 1);
        const name = self.minibuffer.candidates.items[idx].label;
        if (theme_mod.findByName(name)) |t| {
            self.theme = t;
            self.renderer.force_full = true;
        }
    }

    fn handleMinibufferKey(self: *Editor, key: terminal.KeyEvent) !void {
        const act = try self.minibuffer.handleKey(key);
        switch (act) {
            .none => {},
            .input_changed => try self.refreshMinibufferCandidates(),
            .selection_changed => {
                if (self.minibuffer.kind == .theme_picker) self.previewSelectedTheme();
            },
            .cancelled => {
                if (self.minibuffer.kind == .theme_picker) {
                    if (self.minibuffer.saved_theme) |st| {
                        self.theme = st;
                        self.renderer.force_full = true;
                    }
                }
                self.minibuffer.close();
            },
            .send_to_quickfix => {
                if (self.minibuffer.kind == .live_grep) {
                    try self.quickfix.populateFromGrep(self.minibuffer.input.items, &self.fff_grep_resp);
                } else if (self.minibuffer.kind == .find_file) {
                    self.quickfix.clear();
                    try self.quickfix.setTitle("fff Files");
                    for (self.minibuffer.candidates.items) |c| {
                        try self.quickfix.addEntry(c.label, c.line orelse 1, c.col orelse 1, c.detail, .plain);
                    }
                } else if (self.minibuffer.kind == .git_status) {
                    self.quickfix.clear();
                    try self.quickfix.setTitle("Git Status");
                    for (self.minibuffer.candidates.items) |c| {
                        if (c.payload_idx < self.git.status_entries.items.len) {
                            const e = self.git.status_entries.items[c.payload_idx];
                            const kind: qf_mod.QuickfixKind = if (e.isConflict())
                                .err
                            else if (e.isUnstaged())
                                .warn
                            else
                                .info;
                            try self.quickfix.addEntry(e.abs_path, 1, 1, e.fileState().badge(), kind);
                        }
                    }
                }
                if (self.quickfix.entries.items.len > 0) {
                    try self.openMinibuffer(.quickfix);
                } else {
                    self.minibuffer.close();
                    self.setMessage(false, "Quickfix list is empty", .{});
                }
            },
            .submit_file => |sf| {
                const path = try self.allocator.dupe(u8, sf.path);
                defer self.allocator.free(path);
                const q_copy = try self.allocator.dupe(u8, self.minibuffer.input.items);
                defer self.allocator.free(q_copy);
                self.minibuffer.close();
                self.fff_finder.trackQuery(q_copy, path);
                try self.openFile(path, sf.line, sf.col);
            },
            .submit_grep => |sg| {
                const path = try self.allocator.dupe(u8, sg.path);
                defer self.allocator.free(path);
                self.minibuffer.close();
                try self.openFile(path, sg.line, sg.col);
            },
            .submit_buffer => |buf_idx| {
                self.minibuffer.close();
                if (buf_idx < self.buffers.items.len) {
                    self.saveCurrentGrappleCursor();
                    if (self.active_buf != buf_idx) self.vim.clearExtraCursors(false);
                    self.currentSlot().cursor = self.vim.cursor;
                    self.active_buf = buf_idx;
                    self.vim.cursor = self.currentSlot().cursor;
                    self.vim.use_tabs = (self.currentSlot().hl.lang_id == .go);
                    self.vim.clampCursor(&self.currentSlot().buf);
                    self.updateWindowTitle();
                }
            },
            .submit_grapple => |g_idx| {
                self.minibuffer.close();
                try self.grappleHopToIndex(g_idx);
            },
            .grapple_remove => |g_idx| {
                const prev_sel = self.minibuffer.selected;
                self.grapple.removeAt(g_idx);
                try self.refreshMinibufferCandidates();
                if (self.minibuffer.candidates.items.len > 0) {
                    self.minibuffer.selected = @min(prev_sel, self.minibuffer.candidates.items.len - 1);
                }
            },
            .grapple_move_up => |g_idx| {
                const new_idx = self.grapple.moveUp(g_idx);
                try self.refreshMinibufferCandidates();
                for (self.minibuffer.candidates.items, 0..) |c, ci| {
                    if (c.payload_idx == new_idx) {
                        self.minibuffer.selected = ci;
                        break;
                    }
                }
            },
            .grapple_move_down => |g_idx| {
                const new_idx = self.grapple.moveDown(g_idx);
                try self.refreshMinibufferCandidates();
                for (self.minibuffer.candidates.items, 0..) |c, ci| {
                    if (c.payload_idx == new_idx) {
                        self.minibuffer.selected = ci;
                        break;
                    }
                }
            },
            .submit_quickfix => |qf_idx| {
                self.minibuffer.close();
                if (qf_idx < self.quickfix.entries.items.len) {
                    self.quickfix.current = qf_idx;
                    try self.jumpToQuickfixCurrent();
                }
            },
            .quickfix_remove => |qf_idx| {
                const prev_sel = self.minibuffer.selected;
                self.quickfix.removeAt(qf_idx);
                try self.refreshMinibufferCandidates();
                if (self.minibuffer.candidates.items.len > 0) {
                    self.minibuffer.selected = @min(prev_sel, self.minibuffer.candidates.items.len - 1);
                }
            },
            .submit_git_status => |gs_idx| {
                self.minibuffer.close();
                if (gs_idx < self.git.status_entries.items.len) {
                    const e = self.git.status_entries.items[gs_idx];
                    const is_conf = e.isConflict();
                    const path = try self.allocator.dupe(u8, e.abs_path);
                    defer self.allocator.free(path);
                    try self.openFile(path, null, null);
                    if (is_conf) {
                        try self.jumpGitConflict(true);
                    }
                }
            },
            .git_stage_toggle => |gs_idx| {
                if (gs_idx < self.git.status_entries.items.len) {
                    const prev_sel = self.minibuffer.selected;
                    const e = self.git.status_entries.items[gs_idx];
                    const rel = try self.allocator.dupe(u8, e.rel_path);
                    defer self.allocator.free(rel);
                    const should_stage = e.isUnstaged() or e.index_status == '?' or e.isConflict();
                    if (should_stage) {
                        _ = self.git.stageFile(rel);
                    } else {
                        _ = self.git.unstageFile(rel);
                    }
                    self.refreshAllOpenBuffersGit();
                    try self.refreshMinibufferCandidates();
                    if (self.minibuffer.candidates.items.len > 0) {
                        self.minibuffer.selected = @min(prev_sel, self.minibuffer.candidates.items.len - 1);
                    }
                }
            },
            .git_discard => |gs_idx| {
                if (gs_idx < self.git.status_entries.items.len) {
                    const prev_sel = self.minibuffer.selected;
                    const e = self.git.status_entries.items[gs_idx];
                    const rel = try self.allocator.dupe(u8, e.rel_path);
                    defer self.allocator.free(rel);
                    if (self.git.discardFile(rel)) {
                        self.reloadCleanOpenBuffers();
                        self.refreshAllOpenBuffersGit();
                        try self.refreshMinibufferCandidates();
                        if (self.minibuffer.candidates.items.len > 0) {
                            self.minibuffer.selected = @min(prev_sel, self.minibuffer.candidates.items.len - 1);
                        }
                    }
                }
            },
            .git_open_commit => {
                try self.openMinibuffer(.git_commit);
            },
            .submit_git_branch => |br_idx| {
                self.minibuffer.close();
                if (br_idx < self.git.branches.items.len) {
                    const bname = try self.allocator.dupe(u8, self.git.branches.items[br_idx].name);
                    defer self.allocator.free(bname);
                    var mbuf: [160]u8 = undefined;
                    const res = self.git.switchBranch(bname, &mbuf);
                    if (res.ok) {
                        self.reloadCleanOpenBuffers();
                        self.refreshAllOpenBuffersGit();
                    }
                    self.setMessage(!res.ok, "Git: {s}", .{res.text});
                }
            },
            .submit_git_log => |lg_idx| {
                self.minibuffer.close();
                if (lg_idx < self.git.commits.items.len) {
                    const hash = self.git.commits.items[lg_idx].hash;
                    if (self.git.showCommitSummary(hash)) |summary| {
                        self.clearHover();
                        self.hover_text = summary;
                    }
                }
            },
            .submit_git_commit => |raw_msg| {
                const msg = try self.allocator.dupe(u8, std.mem.trim(u8, raw_msg, " \t\r\n"));
                defer self.allocator.free(msg);
                self.minibuffer.close();
                if (msg.len == 0) {
                    self.setMessage(true, "Git commit aborted: empty message", .{});
                    return;
                }
                var mbuf: [180]u8 = undefined;
                const res = self.git.commit(msg, &mbuf);
                if (res.ok) {
                    self.refreshAllOpenBuffersGit();
                }
                self.setMessage(!res.ok, "Git: {s}", .{res.text});
            },
            .submit_git_conflict => |payload| {
                self.minibuffer.close();
                if (self.conflict_menu_block != null) {
                    const choice: git_mod.ConflictChoice = switch (payload) {
                        0 => .ours,
                        1 => .theirs,
                        2 => .both,
                        3 => .base,
                        else => .none,
                    };
                    try self.resolveConflictAtCursor(choice);
                } else {
                    const slot = self.currentSlot();
                    if (payload < slot.git_conflicts.items.len) {
                        const blk = slot.git_conflicts.items[payload];
                        self.vim.cursor = slot.buf.lineStart(blk.start_line);
                        self.vim.updateDesiredCol(&slot.buf);
                        self.centerViewport();
                        self.setMessage(false, "Conflict ({d}/{d}): {s} vs {s}  [Space co/ct/cb/c0 · cc:menu]", .{
                            payload + 1,
                            slot.git_conflicts.items.len,
                            blk.oursName(),
                            blk.theirsName(),
                        });
                    }
                }
            },
            .submit_theme => |tname| {
                const name = try self.allocator.dupe(u8, tname);
                defer self.allocator.free(name);
                self.minibuffer.close();
                if (theme_mod.findByName(name)) |t| {
                    self.theme = t;
                    self.renderer.force_full = true;
                    self.setMessage(false, "Theme: {s}", .{t.name});
                }
            },
            .submit_command => |cmd_name| {
                const cmd = try self.allocator.dupe(u8, cmd_name);
                defer self.allocator.free(cmd);
                self.minibuffer.close();
                try self.executePaletteCommand(cmd);
            },
            .submit_ex => |ex_str| {
                const cmd = try self.allocator.dupe(u8, ex_str);
                defer self.allocator.free(cmd);
                self.minibuffer.close();
                try self.executeExCommand(cmd);
            },
            .submit_search => |ss| {
                const q = try self.allocator.dupe(u8, ss.query);
                defer self.allocator.free(q);
                self.minibuffer.close();
                if (q.len > 0) {
                    self.last_search.clearRetainingCapacity();
                    try self.last_search.appendSlice(self.allocator, q);
                    self.last_search_backward = ss.backward;
                    self.performSearch(q, ss.backward, false, false);
                }
            },
        }
    }

    fn executePaletteCommand(self: *Editor, name: []const u8) !void {
        if (std.mem.eql(u8, name, "find-file")) {
            try self.openMinibuffer(.find_file);
        } else if (std.mem.eql(u8, name, "oil")) {
            try self.handleVimAction(.oil_parent);
        } else if (std.mem.eql(u8, name, "live-grep")) {
            try self.openMinibuffer(.live_grep);
        } else if (std.mem.eql(u8, name, "switch-buffer")) {
            try self.openMinibuffer(.switch_buffer);
        } else if (std.mem.eql(u8, name, "grapple-toggle")) {
            try self.toggleGrappleCurrent();
        } else if (std.mem.eql(u8, name, "grapple-list")) {
            try self.openMinibuffer(.grapple);
        } else if (std.mem.eql(u8, name, "grapple-next")) {
            try self.handleVimAction(.grapple_next);
        } else if (std.mem.eql(u8, name, "grapple-prev")) {
            try self.handleVimAction(.grapple_prev);
        } else if (std.mem.eql(u8, name, "grapple-clear")) {
            self.grapple.clear();
            self.setMessage(false, "Grapple list cleared", .{});
        } else if (std.mem.eql(u8, name, "git-status")) {
            try self.openMinibuffer(.git_status);
        } else if (std.mem.eql(u8, name, "git-commit")) {
            try self.openMinibuffer(.git_commit);
        } else if (std.mem.eql(u8, name, "git-branch")) {
            try self.openMinibuffer(.git_branches);
        } else if (std.mem.eql(u8, name, "git-log")) {
            try self.openMinibuffer(.git_log);
        } else if (std.mem.eql(u8, name, "git-blame")) {
            self.blameCurrentLine();
        } else if (std.mem.eql(u8, name, "git-stage-file")) {
            self.stageCurrentFile();
        } else if (std.mem.eql(u8, name, "git-unstage-file")) {
            self.unstageCurrentFile();
        } else if (std.mem.eql(u8, name, "git-reset-hunk")) {
            try self.resetCurrentHunk();
        } else if (std.mem.eql(u8, name, "git-conflict")) {
            try self.openMinibuffer(.git_conflict);
        } else if (std.mem.eql(u8, name, "preview-image")) {
            if (!try self.tryPreviewImageUnderCursor()) {
                self.setMessage(true, "No image path found on current line (try :img <path>)", .{});
            }
        } else if (std.mem.eql(u8, name, "theme")) {
            try self.openMinibuffer(.theme_picker);
        } else if (std.mem.eql(u8, name, "quickfix-open")) {
            try self.openMinibuffer(.quickfix);
        } else if (std.mem.eql(u8, name, "quickfix-clear")) {
            self.quickfix.clear();
            self.setMessage(false, "Quickfix list cleared", .{});
        } else if (std.mem.eql(u8, name, "quickfix-next")) {
            try self.handleVimAction(.quickfix_next);
        } else if (std.mem.eql(u8, name, "quickfix-prev")) {
            try self.handleVimAction(.quickfix_prev);
        } else if (std.mem.eql(u8, name, "quickfix-lsp-diagnostics")) {
            try self.populateQuickfixFromLsp();
        } else if (std.mem.eql(u8, name, "lsp-definition")) {
            try self.handleVimAction(.lsp_definition);
        } else if (std.mem.eql(u8, name, "lsp-references")) {
            try self.handleVimAction(.lsp_references);
        } else if (std.mem.eql(u8, name, "lsp-hover")) {
            try self.handleVimAction(.lsp_hover);
        } else if (std.mem.eql(u8, name, "lsp-restart")) {
            self.lsp.stop();
            self.currentSlot().lsp_opened = false;
            try self.ensureLspForCurrent();
            self.setMessage(false, "LSP restart triggered", .{});
        } else if (std.mem.eql(u8, name, "format-buffer")) {
            try self.formatCurrentBuffer();
        } else if (std.mem.eql(u8, name, "organize-imports")) {
            try self.organizeCurrentImports();
        } else if (std.mem.eql(u8, name, "toggle-format-on-save")) {
            self.format_on_save = !self.format_on_save;
            self.organize_imports_on_save = self.format_on_save;
            self.setMessage(false, "Format & organize imports on save: {s}", .{if (self.format_on_save) "ON" else "OFF"});
        } else if (std.mem.eql(u8, name, "toggle-relative-numbers")) {
            self.relative_line_numbers = !self.relative_line_numbers;
            self.setMessage(false, "Relative line numbers: {s}", .{if (self.relative_line_numbers) "ON" else "OFF"});
        } else if (std.mem.eql(u8, name, "go-test")) {
            try self.runMake("go test ./...");
        } else if (std.mem.eql(u8, name, "go-vet")) {
            try self.runMake("go vet ./...");
        } else if (std.mem.eql(u8, name, "go-build")) {
            try self.runMake("go build ./...");
        } else if (std.mem.eql(u8, name, "make")) {
            const default_cmd = if (self.currentSlot().hl.lang_id == .go) "go build ./..." else "zig build";
            try self.runMake(default_cmd);
        } else if (std.mem.eql(u8, name, "save-buffer")) {
            try self.saveCurrentBuffer();
        } else if (std.mem.eql(u8, name, "quit")) {
            try self.handleVimAction(.quit);
        } else {
            self.setMessage(true, "Unknown command: {s}", .{name});
        }
    }

    fn executeExCommand(self: *Editor, raw: []const u8) !void {
        const trimmed = std.mem.trim(u8, raw, " \t");
        if (trimmed.len == 0) return;

        // Pure numeric line jump (`:42`)
        if (std.fmt.parseInt(u32, trimmed, 10)) |lnum| {
            self.jumpToLineCol(lnum, 1);
            return;
        } else |_| {}

        // Vim/Neovim substitution: `:s/pat/repl/flags`, `:%s/...`, `:'<,'>s/...`, `:1,10s/...`
        {
            const slot = self.currentSlot();
            const cur_line = slot.buf.byteToLine(self.vim.cursor);
            const vis_range: ?regex_mod.LineRange = if (self.vim.last_visual_start_line) |vs| .{
                .start_line = vs,
                .end_line = self.vim.last_visual_end_line orelse vs,
            } else null;
            if (try regex_mod.parseSubstitute(self.allocator, trimmed, cur_line, slot.buf.lineCount(), vis_range)) |spec_val| {
                var spec = spec_val;
                defer spec.deinit(self.allocator);
                self.vim.last_visual_start_line = null;
                self.vim.last_visual_end_line = null;
                try self.executeSubstitute(&spec);
                return;
            }
            self.vim.last_visual_start_line = null;
            self.vim.last_visual_end_line = null;
        }

        var it = std.mem.tokenizeAny(u8, trimmed, " \t");
        const cmd = it.next() orelse return;
        const arg = std.mem.trimStart(u8, trimmed[cmd.len..], " \t");

        if (std.mem.eql(u8, cmd, "q")) {
            try self.handleVimAction(.quit);
        } else if (std.mem.eql(u8, cmd, "q!") or std.mem.eql(u8, cmd, "qa!")) {
            self.running = false;
        } else if (std.mem.eql(u8, cmd, "w")) {
            if (arg.len > 0) try self.currentSlot().buf.setFilePath(arg);
            try self.saveCurrentBuffer();
        } else if (std.mem.eql(u8, cmd, "wq") or std.mem.eql(u8, cmd, "x")) {
            if (arg.len > 0) try self.currentSlot().buf.setFilePath(arg);
            try self.saveCurrentBuffer();
            if (!self.currentSlot().buf.dirty) self.running = false;
        } else if (std.mem.eql(u8, cmd, "e") or std.mem.eql(u8, cmd, "edit")) {
            if (arg.len > 0) try self.openFile(arg, null, null);
        } else if (std.mem.eql(u8, cmd, "find")) {
            try self.openMinibuffer(.find_file);
        } else if (std.mem.eql(u8, cmd, "oil")) {
            if (arg.len > 0) {
                try self.openFile(arg, null, null);
            } else {
                try self.handleVimAction(.oil_parent);
            }
        } else if (std.mem.eql(u8, cmd, "img") or std.mem.eql(u8, cmd, "image")) {
            if (arg.len > 0) {
                if (!try self.previewImagePath(arg)) {
                    self.setMessage(true, "Image not found: {s}", .{arg});
                }
            } else if (!try self.tryPreviewImageUnderCursor()) {
                self.setMessage(true, "No image path on current line (usage: :img <path>)", .{});
            }
        } else if (std.mem.eql(u8, cmd, "gtag")) {
            try self.toggleGrappleCurrent();
        } else if (std.mem.eql(u8, cmd, "grapple")) {
            if (arg.len == 0 or std.mem.eql(u8, arg, "list") or std.mem.eql(u8, arg, "tags")) {
                try self.openMinibuffer(.grapple);
            } else if (std.mem.eql(u8, arg, "toggle") or std.mem.eql(u8, arg, "tag")) {
                try self.toggleGrappleCurrent();
            } else if (std.mem.eql(u8, arg, "next")) {
                try self.handleVimAction(.grapple_next);
            } else if (std.mem.eql(u8, arg, "prev")) {
                try self.handleVimAction(.grapple_prev);
            } else if (std.mem.eql(u8, arg, "clear") or std.mem.eql(u8, arg, "reset")) {
                self.grapple.clear();
                self.setMessage(false, "Grapple list cleared", .{});
            } else if (arg.len == 1) {
                if (grapple_mod.slotIndex(arg[0])) |sidx| {
                    try self.grappleHopToIndex(sidx);
                } else {
                    self.setMessage(true, "Unknown grapple slot '{s}' (valid: {s})", .{ arg, grapple_mod.slot_keys });
                }
            } else {
                self.setMessage(true, "Usage: :grapple [toggle|list|next|prev|clear|h|j|k|l|y|u|i|o]", .{});
            }
        } else if (std.mem.eql(u8, cmd, "Git") or std.mem.eql(u8, cmd, "git") or std.mem.eql(u8, cmd, "Gstatus")) {
            if (arg.len == 0 or std.mem.eql(u8, arg, "status")) {
                try self.openMinibuffer(.git_status);
            } else if (std.mem.eql(u8, arg, "commit")) {
                try self.openMinibuffer(.git_commit);
            } else if (std.mem.eql(u8, arg, "branch")) {
                try self.openMinibuffer(.git_branches);
            } else if (std.mem.eql(u8, arg, "log")) {
                try self.openMinibuffer(.git_log);
            } else if (std.mem.eql(u8, arg, "blame")) {
                self.blameCurrentLine();
            } else if (std.mem.eql(u8, arg, "add") or std.mem.eql(u8, arg, "stage")) {
                self.stageCurrentFile();
            } else if (std.mem.eql(u8, arg, "unstage")) {
                self.unstageCurrentFile();
            } else if (std.mem.eql(u8, arg, "conflict") or std.mem.eql(u8, arg, "conflicts")) {
                try self.openMinibuffer(.git_conflict);
            } else if (std.mem.eql(u8, arg, "reset")) {
                try self.resetCurrentHunk();
            } else {
                self.setMessage(true, "Usage: :Git [status|commit|branch|log|blame|add|unstage|conflict|reset]", .{});
            }
        } else if (std.mem.eql(u8, cmd, "Gcommit")) {
            if (arg.len > 0) {
                var mbuf: [180]u8 = undefined;
                const res = self.git.commit(arg, &mbuf);
                if (res.ok) self.refreshAllOpenBuffersGit();
                self.setMessage(!res.ok, "Git: {s}", .{res.text});
            } else {
                try self.openMinibuffer(.git_commit);
            }
        } else if (std.mem.eql(u8, cmd, "Gbranch")) {
            if (arg.len > 0) {
                var mbuf: [160]u8 = undefined;
                const res = self.git.switchBranch(arg, &mbuf);
                if (res.ok) {
                    self.reloadCleanOpenBuffers();
                    self.refreshAllOpenBuffersGit();
                }
                self.setMessage(!res.ok, "Git: {s}", .{res.text});
            } else {
                try self.openMinibuffer(.git_branches);
            }
        } else if (std.mem.eql(u8, cmd, "Glog")) {
            try self.openMinibuffer(.git_log);
        } else if (std.mem.eql(u8, cmd, "Gblame")) {
            self.blameCurrentLine();
        } else if (std.mem.eql(u8, cmd, "Gadd") or std.mem.eql(u8, cmd, "Gstage")) {
            self.stageCurrentFile();
        } else if (std.mem.eql(u8, cmd, "Gunstage")) {
            self.unstageCurrentFile();
        } else if (std.mem.eql(u8, cmd, "Gconflict")) {
            try self.openMinibuffer(.git_conflict);
        } else if (std.mem.eql(u8, cmd, "Greset")) {
            try self.resetCurrentHunk();
        } else if (std.mem.eql(u8, cmd, "bn") or std.mem.eql(u8, cmd, "bnext")) {
            self.saveCurrentGrappleCursor();
            if (self.buffers.items.len > 1) self.vim.clearExtraCursors(false);
            self.currentSlot().cursor = self.vim.cursor;
            self.active_buf = (self.active_buf + 1) % self.buffers.items.len;
            self.vim.cursor = self.currentSlot().cursor;
            self.vim.use_tabs = (self.currentSlot().hl.lang_id == .go);
            self.updateWindowTitle();
        } else if (std.mem.eql(u8, cmd, "bp") or std.mem.eql(u8, cmd, "bprev")) {
            self.saveCurrentGrappleCursor();
            if (self.buffers.items.len > 1) self.vim.clearExtraCursors(false);
            self.currentSlot().cursor = self.vim.cursor;
            self.active_buf = if (self.active_buf == 0) self.buffers.items.len - 1 else self.active_buf - 1;
            self.vim.cursor = self.currentSlot().cursor;
            self.vim.use_tabs = (self.currentSlot().hl.lang_id == .go);
            self.updateWindowTitle();
        } else if (std.mem.eql(u8, cmd, "theme") or std.mem.eql(u8, cmd, "colorscheme")) {
            if (arg.len == 0) {
                try self.openMinibuffer(.theme_picker);
            } else if (theme_mod.findByName(arg)) |t| {
                self.theme = t;
                self.renderer.force_full = true;
                self.setMessage(false, "Theme: {s}", .{t.name});
            } else {
                self.setMessage(true, "Unknown theme '{s}' (try: nord, nord-light, tokyo-night, catppuccin-mocha, gruvbox-dark, kanagawa)", .{arg});
            }
        } else if (std.mem.eql(u8, cmd, "copen") or std.mem.eql(u8, cmd, "cwindow")) {
            try self.openMinibuffer(.quickfix);
        } else if (std.mem.eql(u8, cmd, "cclose")) {
            if (self.minibuffer.kind == .quickfix) self.minibuffer.close();
            self.quickfix.clear();
            self.setMessage(false, "Quickfix list cleared", .{});
        } else if (std.mem.eql(u8, cmd, "cn") or std.mem.eql(u8, cmd, "cnext")) {
            try self.handleVimAction(.quickfix_next);
        } else if (std.mem.eql(u8, cmd, "cp") or std.mem.eql(u8, cmd, "cprev")) {
            try self.handleVimAction(.quickfix_prev);
        } else if (std.mem.eql(u8, cmd, "cfirst")) {
            if (self.quickfix.first() != null) try self.jumpToQuickfixCurrent();
        } else if (std.mem.eql(u8, cmd, "clast")) {
            if (self.quickfix.last() != null) try self.jumpToQuickfixCurrent();
        } else if (std.mem.eql(u8, cmd, "cc")) {
            const idx = std.fmt.parseInt(usize, arg, 10) catch 1;
            if (self.quickfix.select(idx) != null) try self.jumpToQuickfixCurrent();
        } else if (std.mem.eql(u8, cmd, "grep") or std.mem.eql(u8, cmd, "vimgrep")) {
            if (arg.len == 0) {
                try self.openMinibuffer(.live_grep);
            } else {
                try self.fff_finder.liveGrep(arg, 200, &self.fff_grep_resp);
                try self.quickfix.populateFromGrep(arg, &self.fff_grep_resp);
                if (self.quickfix.entries.items.len > 0) {
                    try self.openMinibuffer(.quickfix);
                } else {
                    self.setMessage(false, "No matches for '{s}'", .{arg});
                }
            }
        } else if (std.mem.eql(u8, cmd, "make")) {
            const default_cmd = if (self.currentSlot().hl.lang_id == .go) "go build ./..." else "zig build";
            try self.runMake(if (arg.len > 0) arg else default_cmd);
        } else if (std.mem.eql(u8, cmd, "gotest")) {
            if (arg.len > 0) {
                var cbuf: [256]u8 = undefined;
                const full = std.fmt.bufPrint(&cbuf, "go test {s}", .{arg}) catch "go test ./...";
                try self.runMake(full);
            } else {
                try self.runMake("go test ./...");
            }
        } else if (std.mem.eql(u8, cmd, "govet")) {
            try self.runMake("go vet ./...");
        } else if (std.mem.eql(u8, cmd, "gobuild")) {
            try self.runMake("go build ./...");
        } else if (std.mem.eql(u8, cmd, "fmt") or std.mem.eql(u8, cmd, "format")) {
            try self.formatCurrentBuffer();
        } else if (std.mem.eql(u8, cmd, "imports") or std.mem.eql(u8, cmd, "goimports")) {
            try self.organizeCurrentImports();
        } else if (std.mem.eql(u8, cmd, "set")) {
            var opt_it = std.mem.tokenizeAny(u8, arg, " \t");
            var any = false;
            while (opt_it.next()) |opt| {
                any = true;
                if (std.mem.eql(u8, opt, "formatonsave")) {
                    self.format_on_save = true;
                    self.organize_imports_on_save = true;
                    self.setMessage(false, "formatonsave enabled", .{});
                } else if (std.mem.eql(u8, opt, "noformatonsave")) {
                    self.format_on_save = false;
                    self.organize_imports_on_save = false;
                    self.setMessage(false, "formatonsave disabled", .{});
                } else if (std.mem.eql(u8, opt, "relativenumber") or std.mem.eql(u8, opt, "rnu")) {
                    self.relative_line_numbers = true;
                    self.setMessage(false, "relativenumber enabled", .{});
                } else if (std.mem.eql(u8, opt, "norelativenumber") or std.mem.eql(u8, opt, "nornu")) {
                    self.relative_line_numbers = false;
                    self.setMessage(false, "relativenumber disabled", .{});
                } else if (std.mem.eql(u8, opt, "relativenumber!") or std.mem.eql(u8, opt, "rnu!")) {
                    self.relative_line_numbers = !self.relative_line_numbers;
                    self.setMessage(false, "relativenumber {s}", .{if (self.relative_line_numbers) "enabled" else "disabled"});
                } else if (std.mem.eql(u8, opt, "number") or std.mem.eql(u8, opt, "nu")) {
                    self.setMessage(false, "number enabled", .{});
                } else {
                    self.setMessage(true, "Unknown option: {s} (try relativenumber / rnu / nornu / formatonsave)", .{opt});
                    break;
                }
            }
            if (!any) {
                self.setMessage(false, "rnu={s}  formatonsave={s}", .{
                    if (self.relative_line_numbers) "on" else "off",
                    if (self.format_on_save) "on" else "off",
                });
            }
        } else if (std.mem.eql(u8, cmd, "noh") or std.mem.eql(u8, cmd, "nohlsearch")) {
            self.search_hl_active = false;
        } else if (std.mem.eql(u8, cmd, "qflsp")) {
            try self.populateQuickfixFromLsp();
        } else if (std.mem.eql(u8, cmd, "lsp")) {
            try self.ensureLspForCurrent();
            self.setMessage(false, "LSP: {s} ({s})", .{
                self.currentSlot().hl.lang_id.displayName(),
                if (self.lsp.initialized) "ready" else if (self.lsp.isRunning()) "starting" else "inactive",
            });
        } else {
            self.setMessage(true, "Not an editor command: :{s}", .{cmd});
        }
    }

    fn executeSubstitute(self: *Editor, spec: *const regex_mod.SubstituteSpec) !void {
        const slot = self.currentSlot();
        const raw_pat = if (spec.pattern.len > 0) spec.pattern else self.last_search.items;
        if (raw_pat.len == 0) {
            self.setMessage(true, "No previous regular expression", .{});
            return;
        }

        // Build pattern with explicit \c or \C prefix if /i or /I flag was given
        var pat_buf: std.ArrayList(u8) = .empty;
        defer pat_buf.deinit(self.allocator);
        if (spec.flags.ignore_case) {
            try pat_buf.appendSlice(self.allocator, "\\c");
        } else if (spec.flags.case_sensitive) {
            try pat_buf.appendSlice(self.allocator, "\\C");
        }
        try pat_buf.appendSlice(self.allocator, raw_pat);

        var re = regex_mod.Regex.compile(self.allocator, pat_buf.items) catch |err| {
            self.setMessage(true, "Invalid regex ({s}): {s}", .{ @errorName(err), raw_pat });
            return;
        };
        errdefer re.deinit();

        // Remember pattern as last search (just like Vim/Neovim)
        self.last_search.clearRetainingCapacity();
        try self.last_search.appendSlice(self.allocator, raw_pat);

        // Count-only mode (`/n`)
        if (spec.flags.count_only) {
            defer re.deinit();
            var matches: usize = 0;
            var lines: usize = 0;
            var li = spec.range.start_line;
            while (li <= spec.range.end_line and li < slot.buf.lineCount()) : (li += 1) {
                const line_bytes = try slot.buf.lineSlice(li, &self.line_scratch);
                var col: usize = 0;
                var line_hits: usize = 0;
                while (col <= line_bytes.len) {
                    const m = re.findInLine(line_bytes, col) orelse break;
                    line_hits += 1;
                    if (!spec.flags.global) break;
                    col = if (m.end > m.start) m.end else m.start + 1;
                }
                if (line_hits > 0) {
                    matches += line_hits;
                    lines += 1;
                }
            }
            if (matches == 0) {
                self.setMessage(true, "Pattern not found: {s}", .{raw_pat});
            } else {
                self.setMessage(false, "{d} match(es) on {d} line(s)", .{ matches, lines });
            }
            return;
        }

        // Interactive confirmation mode (`/c`)
        if (spec.flags.confirm) {
            if (self.sub_confirm) |*old| old.deinit(self.allocator);
            self.sub_confirm = null;

            const first = try findNextSubMatch(&re, &slot.buf, spec.range.start_line, spec.range.end_line, 0, &self.line_scratch);
            if (first == null) {
                re.deinit();
                self.setMessage(true, "Pattern not found: {s}", .{raw_pat});
                return;
            }
            const f = first.?;
            slot.buf.beginUndoGroup();
            self.sub_confirm = .{
                .regex = re,
                .replacement = try self.allocator.dupe(u8, spec.replacement),
                .global = spec.flags.global,
                .cur_line = f.line,
                .end_line = spec.range.end_line,
                .search_col = f.col_end,
                .active_match = f.span,
            };
            self.vim.cursor = f.span.start;
            self.vim.updateDesiredCol(&slot.buf);
            self.centerViewport();
            return;
        }

        // Immediate non-interactive substitution
        defer re.deinit();
        slot.buf.beginUndoGroup();

        var total_subs: usize = 0;
        var total_lines: usize = 0;
        var li = spec.range.start_line;
        var end_line = spec.range.end_line;
        var last_cursor: ?usize = null;

        while (li <= end_line and li < slot.buf.lineCount()) {
            var col: usize = 0;
            var line_changed = false;
            var extra_lines: usize = 0;

            while (true) {
                const line_bytes = try slot.buf.lineSlice(li, &self.line_scratch);
                if (col > line_bytes.len) break;
                const m = re.findInLine(line_bytes, col) orelse break;

                const matched_text = try self.allocator.dupe(u8, line_bytes[m.start..m.end]);
                defer self.allocator.free(matched_text);
                const expanded = try regex_mod.expandReplacement(self.allocator, spec.replacement, matched_text);
                defer self.allocator.free(expanded);

                const ls = slot.buf.lineStart(li);
                const abs_start = ls + m.start;
                const match_len = m.end - m.start;
                if (match_len > 0) {
                    try slot.buf.delete(abs_start, match_len, self.vim.cursor);
                }
                if (expanded.len > 0) {
                    try slot.buf.insert(abs_start, expanded, abs_start);
                }

                total_subs += 1;
                line_changed = true;
                last_cursor = abs_start;

                // Track any newlines introduced by replacement
                const nl_added = std.mem.count(u8, expanded, "\n");
                if (nl_added > 0) {
                    extra_lines += nl_added;
                    end_line += nl_added;
                    // Continue scanning remainder on the new line after the last inserted '\n'
                    li += nl_added;
                    const last_nl = std.mem.lastIndexOfScalar(u8, expanded, '\n').?;
                    col = expanded.len - last_nl - 1;
                    if (match_len == 0) col += 1;
                } else {
                    col = m.start + expanded.len;
                    if (match_len == 0) col += 1;
                }

                if (!spec.flags.global) break;
            }

            if (line_changed) total_lines += 1;
            li += 1;
        }

        if (total_subs == 0) {
            self.setMessage(true, "Pattern not found: {s}", .{raw_pat});
        } else {
            if (last_cursor) |lc| {
                self.vim.cursor = @min(lc, slot.buf.len());
                self.vim.clampCursor(&slot.buf);
                self.vim.updateDesiredCol(&slot.buf);
                self.centerViewport();
            }
            self.setMessage(false, "{d} substitution(s) on {d} line(s)", .{ total_subs, total_lines });
        }
    }

    const FoundSubMatch = struct {
        line: usize,
        col_end: usize,
        span: regex_mod.MatchSpan,
    };

    fn findNextSubMatch(
        re: *regex_mod.Regex,
        buf: *const Buffer,
        start_line: usize,
        end_line: usize,
        start_col: usize,
        scratch: *std.ArrayList(u8),
    ) !?FoundSubMatch {
        var li = start_line;
        var col = start_col;
        while (li <= end_line and li < buf.lineCount()) : (li += 1) {
            const line_bytes = try buf.lineSlice(li, scratch);
            if (col <= line_bytes.len) {
                if (re.findInLine(line_bytes, col)) |m| {
                    const ls = buf.lineStart(li);
                    return .{
                        .line = li,
                        .col_end = if (m.end > m.start) m.end else m.start + 1,
                        .span = .{ .start = ls + m.start, .end = ls + m.end },
                    };
                }
            }
            col = 0;
        }
        return null;
    }

    fn applyActiveSubMatch(self: *Editor, sc: *SubConfirmState) !void {
        const slot = self.currentSlot();
        const abs_start = sc.active_match.start;
        const abs_end = sc.active_match.end;
        const match_len = abs_end - abs_start;

        const matched_text = try slot.buf.copyRangeAlloc(self.allocator, abs_start, abs_end);
        defer self.allocator.free(matched_text);
        const expanded = try regex_mod.expandReplacement(self.allocator, sc.replacement, matched_text);
        defer self.allocator.free(expanded);

        if (match_len > 0) {
            try slot.buf.delete(abs_start, match_len, abs_start);
        }
        if (expanded.len > 0) {
            try slot.buf.insert(abs_start, expanded, abs_start);
        }

        sc.replaced_count += 1;
        if (sc.last_modified_line == null or sc.last_modified_line.? != sc.cur_line) {
            sc.modified_lines += 1;
            sc.last_modified_line = sc.cur_line;
        }
        self.vim.cursor = @min(abs_start, slot.buf.len());

        const nl_added = std.mem.count(u8, expanded, "\n");
        if (nl_added > 0) {
            sc.cur_line += nl_added;
            sc.end_line += nl_added;
            const last_nl = std.mem.lastIndexOfScalar(u8, expanded, '\n').?;
            sc.search_col = expanded.len - last_nl - 1;
            if (match_len == 0) sc.search_col += 1;
        } else {
            const ls = slot.buf.lineStart(sc.cur_line);
            sc.search_col = (abs_start - ls) + expanded.len;
            if (match_len == 0) sc.search_col += 1;
        }
    }

    fn finishSubConfirm(self: *Editor) void {
        if (self.sub_confirm) |*sc| {
            const subs = sc.replaced_count;
            const lines = sc.modified_lines;
            sc.deinit(self.allocator);
            self.sub_confirm = null;
            const slot = self.currentSlot();
            self.vim.clampCursor(&slot.buf);
            self.vim.updateDesiredCol(&slot.buf);
            self.ensureCursorVisible();
            if (subs > 0) {
                self.setMessage(false, "{d} substitution(s) on {d} line(s)", .{ subs, lines });
            } else {
                self.setMessage(false, "0 substitutions", .{});
            }
        }
    }

    fn advanceSubConfirm(self: *Editor, sc: *SubConfirmState) !bool {
        const slot = self.currentSlot();
        const next_line = if (sc.global) sc.cur_line else sc.cur_line + 1;
        const next_col = if (sc.global) sc.search_col else 0;
        if (try findNextSubMatch(&sc.regex, &slot.buf, next_line, sc.end_line, next_col, &self.line_scratch)) |m| {
            sc.cur_line = m.line;
            sc.search_col = m.col_end;
            sc.active_match = m.span;
            self.vim.cursor = m.span.start;
            self.vim.updateDesiredCol(&slot.buf);
            self.centerViewport();
            return true;
        }
        return false;
    }

    fn handleSubConfirmKey(self: *Editor, key: terminal.KeyEvent) !void {
        const sc = &(self.sub_confirm orelse return);

        // Quit/cancel: q, Esc, Ctrl-g, Ctrl-c
        if (key.code == .escape or key.isChar('q') or key.isCtrl('g') or key.isCtrl('c')) {
            self.finishSubConfirm();
            return;
        }

        // Replace this match and advance: y / Enter
        if (key.isChar('y') or key.code == .enter) {
            try self.applyActiveSubMatch(sc);
            if (!try self.advanceSubConfirm(sc)) {
                self.finishSubConfirm();
            }
            return;
        }

        // Skip this match and advance: n / Space
        if (key.isChar('n') or key.isChar(' ')) {
            if (!try self.advanceSubConfirm(sc)) {
                self.finishSubConfirm();
            }
            return;
        }

        // Replace this match and stop: l (last)
        if (key.isChar('l')) {
            try self.applyActiveSubMatch(sc);
            self.finishSubConfirm();
            return;
        }

        // Replace this match and ALL remaining matches: a
        if (key.isChar('a')) {
            while (true) {
                try self.applyActiveSubMatch(sc);
                if (!try self.advanceSubConfirm(sc)) break;
            }
            self.finishSubConfirm();
            return;
        }
    }

    fn populateQuickfixFromLsp(self: *Editor) !void {
        self.quickfix.clear();
        try self.quickfix.setTitle("LSP Diagnostics");
        for (self.lsp.diagnostics.items) |d| {
            const path = try lsp_mod.uriToPath(self.allocator, d.uri);
            defer self.allocator.free(path);
            const kind: qf_mod.QuickfixKind = switch (d.severity) {
                .err => .err,
                .warn => .warn,
                .info => .info,
                .hint => .note,
            };
            try self.quickfix.addEntry(path, d.start_line + 1, d.start_col + 1, d.message, kind);
        }
        if (self.quickfix.entries.items.len > 0) {
            try self.openMinibuffer(.quickfix);
        } else {
            self.setMessage(false, "LSP: 0 diagnostics", .{});
        }
    }

    fn runMake(self: *Editor, cmd_str: []const u8) !void {
        const res = std.process.run(self.allocator, self.io, .{
            .argv = &.{ "sh", "-c", cmd_str },
            .stdout_limit = .limited(2 * 1024 * 1024),
            .stderr_limit = .limited(2 * 1024 * 1024),
        }) catch |err| {
            self.setMessage(true, ":make failed: {s}", .{@errorName(err)});
            return;
        };
        defer self.allocator.free(res.stdout);
        defer self.allocator.free(res.stderr);

        const exit_ok = switch (res.term) {
            .exited => |code| code == 0,
            else => false,
        };
        const exit_code: u8 = switch (res.term) {
            .exited => |code| code,
            else => 1,
        };

        var combined: std.ArrayList(u8) = .empty;
        defer combined.deinit(self.allocator);
        try combined.appendSlice(self.allocator, res.stderr);
        if (res.stderr.len > 0 and res.stdout.len > 0) {
            try combined.append(self.allocator, '\n');
        }
        try combined.appendSlice(self.allocator, res.stdout);

        var tbuf: [128]u8 = undefined;
        const title = std.fmt.bufPrint(&tbuf, ":make {s}", .{cmd_str}) catch ":make";
        const count = try self.quickfix.parseCompilerOutput(title, combined.items);
        if (count > 0) {
            try self.jumpToQuickfixCurrent();
            try self.openMinibuffer(.quickfix);
            if (exit_ok) {
                self.setMessage(false, ":make `{s}` finished with {d} diagnostic(s)", .{ cmd_str, count });
            } else {
                self.setMessage(true, ":make `{s}` failed (exit {d}, {d} diagnostic(s))", .{ cmd_str, exit_code, count });
            }
        } else if (!exit_ok) {
            // Command exited non-zero without structured `file:line:col` lines
            // (e.g., missing go.mod, no Go files, invalid module, build tool error).
            // Populate Quickfix with the raw error lines so the user sees why it failed!
            const fallback_file = self.currentSlot().displayName();
            var first_err: []const u8 = "build failed";
            var lines = std.mem.splitScalar(u8, combined.items, '\n');
            while (lines.next()) |raw_line| {
                const line = std.mem.trim(u8, raw_line, " \t\r");
                if (line.len == 0) continue;
                if (std.mem.eql(u8, first_err, "build failed")) first_err = line;
                try self.quickfix.addEntry(fallback_file, 1, 1, line, .err);
            }
            if (self.quickfix.entries.items.len > 0) {
                try self.openMinibuffer(.quickfix);
            }
            self.setMessage(true, ":make `{s}` failed (exit {d}): {s}", .{ cmd_str, exit_code, first_err });
        } else {
            self.setMessage(false, ":make `{s}` succeeded (0 errors)", .{cmd_str});
        }
    }

    // -------------------------------------------------------------------------
    // Viewport & Layout Computation
    // -------------------------------------------------------------------------

    const Layout = struct {
        editor_rows: u16,
        status_row: u16,
        mb_start_row: u16,
        mb_rows: u16,
        gutter_width: u16,
    };

    fn computeLayout(self: *const Editor) Layout {
        const rows = self.renderer.rows;
        const mb_rows: u16 = if (self.minibuffer.isActive()) self.minibuffer.visibleHeight(rows) else 1;
        const mb_start: u16 = rows -| mb_rows;
        const status_row: u16 = mb_start -| 1;
        const editor_rows: u16 = status_row;

        const lines = self.buffers.items[self.active_buf].buf.lineCount();
        var digits: u16 = 3;
        var n = lines;
        while (n >= 1000) : (n /= 10) digits += 1;
        // 2 cols for diagnostic sign + digits + 1 git gutter sign col + 1 space
        const gutter_width: u16 = 2 + digits + 2;

        return .{
            .editor_rows = editor_rows,
            .status_row = status_row,
            .mb_start_row = mb_start,
            .mb_rows = mb_rows,
            .gutter_width = gutter_width,
        };
    }

    fn ensureCursorVisible(self: *Editor) void {
        const layout = self.computeLayout();
        const slot = self.currentSlot();
        const pt = slot.buf.byteToPoint(self.vim.cursor);
        const row: usize = pt.row;
        const col: usize = slot.buf.byteToDisplayCol(pt.row, pt.col);

        if (layout.editor_rows > 0) {
            if (row < slot.scroll_row) {
                slot.scroll_row = row;
            } else if (row >= slot.scroll_row + layout.editor_rows) {
                slot.scroll_row = row - layout.editor_rows + 1;
            }
        }
        const text_cols = self.renderer.cols -| layout.gutter_width;
        if (text_cols > 0) {
            if (col < slot.scroll_col) {
                slot.scroll_col = col;
            } else if (col >= slot.scroll_col + text_cols) {
                slot.scroll_col = col - text_cols + 1;
            }
        }
    }

    fn centerViewport(self: *Editor) void {
        const layout = self.computeLayout();
        const slot = self.currentSlot();
        const row = slot.buf.byteToLine(self.vim.cursor);
        slot.scroll_row = row -| (layout.editor_rows / 2);
    }

    // -------------------------------------------------------------------------
    // Rendering Pipeline (Zero Steady-State Allocations, Single-Syscall Frame)
    // -------------------------------------------------------------------------

    pub fn render(self: *Editor) !void {
        const t = self.theme;
        const cols = self.renderer.cols;
        const layout = self.computeLayout();
        const slot = self.currentSlot();

        self.renderer.clear(t.fg, t.bg);

        // 1. Update Tree-sitter incrementally & query ONLY visible viewport bytes
        const had_force_full = self.renderer.force_full;
        const cur_pt = slot.buf.byteToPoint(self.vim.cursor);
        var desired_gfx_img: ?*const kitty_gfx.LoadedImage = null;
        var desired_gfx_rect: ?kitty_gfx.PlacementRect = null;

        if (slot.image) |*bimg| {
            // Image buffer view (header bar at row 0 + GPU-rendered Kitty image below)
            if (layout.editor_rows > 0) {
                self.renderer.fillRect(0, 0, 1, cols, .{ .fg = t.status_fg, .bg = t.popup_bg });
                var hbuf: [256]u8 = undefined;
                const hdr = std.fmt.bufPrint(
                    &hbuf,
                    " ▣ {s}  ·  {s} {d}×{d}  ·  {d} KB  ·  zoom {d}%  [+/_ zoom · 0 fit · - parent]",
                    .{
                        slot.displayName(),
                        bimg.format.label(),
                        bimg.width,
                        bimg.height,
                        (bimg.orig_size_bytes + 1023) / 1024,
                        bimg.zoom_pct,
                    },
                ) catch " Image ";
                _ = self.renderer.drawText(0, 0, cols, hdr, .{
                    .fg = t.minibuffer_prompt,
                    .bg = t.popup_bg,
                    .attrs = .{ .bold = true },
                });
            }
            if (!self.minibuffer.isActive() and self.hover_text == null and self.preview_image == null and layout.editor_rows > 2 and cols > 2) {
                desired_gfx_img = bimg;
                desired_gfx_rect = kitty_gfx.computePlacement(
                    bimg.width,
                    bimg.height,
                    1,
                    1,
                    layout.editor_rows - 1,
                    cols - 2,
                    cols,
                    self.renderer.rows,
                    self.win_xpixel,
                    self.win_ypixel,
                    bimg.zoom_pct,
                );
            }
        } else {
        slot.hl.update(&slot.buf);
        try self.ensureBufferGitComputed(slot);
        const first_vis_line = slot.scroll_row;
        const last_vis_line = @min(slot.scroll_row + layout.editor_rows, slot.buf.lineCount());
        const vis_start_byte = slot.buf.lineStart(first_vis_line);
        const vis_end_byte = if (last_vis_line > 0) slot.buf.lineEnd(last_vis_line - 1) else 0;
        try slot.hl.queryViewport(&slot.buf, vis_start_byte, vis_end_byte, &self.hl_spans);

        // 2. Render Editor Buffer Viewport
        const vr = self.vim.visualRange(&slot.buf);
        var span_idx: usize = 0;

        var screen_r: u16 = 0;
        while (screen_r < layout.editor_rows) : (screen_r += 1) {
            const line_idx = slot.scroll_row + screen_r;
            if (line_idx >= slot.buf.lineCount()) {
                self.renderer.setCell(screen_r, 2, '~', .{ .fg = t.gutter_fg, .bg = t.bg });
                continue;
            }

            const is_cur_line = (line_idx == cur_pt.row);
            const git_mark: git_mod.LineMark = if (line_idx < slot.git_marks.items.len)
                slot.git_marks.items[line_idx]
            else
                .none;
            const is_vline_selected = if (vr) |vrange|
                vrange.linewise and line_idx >= vrange.start_line and line_idx <= vrange.end_line
            else
                false;
            const conflict_bg: ?Rgb = switch (git_mark) {
                .conflict_marker_ours => git_mod.mixRgb(t.git_added, t.bg, 32, 100),
                .conflict_ours => git_mod.mixRgb(t.git_added, t.bg, 16, 100),
                .conflict_base => git_mod.mixRgb(t.diag_warn, t.bg, 16, 100),
                .conflict_sep => git_mod.mixRgb(t.diag_error, t.bg, 22, 100),
                .conflict_theirs => git_mod.mixRgb(t.diag_info, t.bg, 16, 100),
                .conflict_marker_theirs => git_mod.mixRgb(t.diag_info, t.bg, 32, 100),
                else => null,
            };
            const row_bg = if (is_vline_selected)
                t.selection_bg
            else if (conflict_bg) |cbg|
                cbg
            else if (is_cur_line)
                t.cursor_line_bg
            else
                t.bg;
            if (is_vline_selected or conflict_bg != null or is_cur_line) {
                self.renderer.fillRect(screen_r, layout.gutter_width, 1, cols -| layout.gutter_width, .{ .fg = t.fg, .bg = row_bg });
            }

            // Gutter: LSP diagnostic sign + line number + Git gutter sign
            var line_diag: ?*const lsp_mod.Diagnostic = null;
            if (slot.uri) |uri| {
                for (self.lsp.diagnostics.items) |*d| {
                    if (d.start_line == line_idx and std.mem.eql(u8, d.uri, uri)) {
                        if (line_diag == null or @intFromEnum(d.severity) < @intFromEnum(line_diag.?.severity)) {
                            line_diag = d;
                        }
                    }
                }
            }
            if (line_diag) |d| {
                const sign_ch: u21 = switch (d.severity) {
                    .err => 'E',
                    .warn => 'W',
                    .info => 'I',
                    .hint => 'H',
                };
                const sign_fg = switch (d.severity) {
                    .err => t.diag_error,
                    .warn => t.diag_warn,
                    .info => t.diag_info,
                    .hint => t.diag_hint,
                };
                self.renderer.setCell(screen_r, 0, sign_ch, .{ .fg = sign_fg, .bg = t.gutter_bg, .attrs = .{ .bold = true } });
            }

            var lnum_buf: [16]u8 = undefined;
            const display_lnum: usize = if (self.relative_line_numbers and !is_cur_line)
                (if (line_idx > cur_pt.row) line_idx - cur_pt.row else cur_pt.row - line_idx)
            else
                line_idx + 1;
            const lnum_str = std.fmt.bufPrint(&lnum_buf, "{d}", .{display_lnum}) catch "";
            const git_col = layout.gutter_width -| 2;
            const num_col = git_col -| @as(u16, @intCast(lnum_str.len));
            _ = self.renderer.drawText(screen_r, num_col, git_col, lnum_str, .{
                .fg = if (is_cur_line) t.gutter_active_fg else t.gutter_fg,
                .bg = t.gutter_bg,
                .attrs = .{ .bold = is_cur_line },
            });

            // Dedicated Git gutter sign column (`▎` unstaged, `┃` staged, `▁`/`▔` deleted, conflict bars)
            if (git_mark != .none and git_col < cols) {
                const gsign: struct { ch: u21, fg: Rgb, bold: bool } = switch (git_mark) {
                    .added => .{ .ch = '▎', .fg = t.git_added, .bold = false },
                    .modified => .{ .ch = '▎', .fg = t.git_modified, .bold = false },
                    .deleted_below => .{ .ch = '▁', .fg = t.git_deleted, .bold = true },
                    .deleted_top => .{ .ch = '▔', .fg = t.git_deleted, .bold = true },
                    .staged_added => .{ .ch = '┃', .fg = t.git_added, .bold = true },
                    .staged_modified => .{ .ch = '┃', .fg = t.git_modified, .bold = true },
                    .staged_deleted => .{ .ch = '━', .fg = t.git_deleted, .bold = true },
                    .conflict_marker_ours, .conflict_ours => .{ .ch = '▎', .fg = t.git_added, .bold = true },
                    .conflict_base => .{ .ch = '▎', .fg = t.diag_warn, .bold = true },
                    .conflict_sep => .{ .ch = '═', .fg = t.diag_error, .bold = true },
                    .conflict_theirs, .conflict_marker_theirs => .{ .ch = '▎', .fg = t.diag_info, .bold = true },
                    .none => unreachable,
                };
                self.renderer.setCell(screen_r, git_col, gsign.ch, .{
                    .fg = gsign.fg,
                    .bg = t.gutter_bg,
                    .attrs = .{ .bold = gsign.bold },
                });
            }

            // Line content with Tree-sitter highlights, Visual selection, Search highlights, and LSP curly undercurls
            const line_start_byte = slot.buf.lineStart(line_idx);
            const line_bytes = try slot.buf.lineSlice(line_idx, &self.line_scratch);

            // Compute regex search matches for this visible line (hlsearch)
            self.search_matches.clearRetainingCapacity();
            if (self.search_hl_active) {
                if (self.search_regex) |*re| {
                    re.findAllInLine(self.allocator, line_bytes, &self.search_matches) catch {};
                }
            }
            var sm_idx: usize = 0;

            // Advance `span_idx` to first span overlapping this line
            while (span_idx < self.hl_spans.items.len and self.hl_spans.items[span_idx].end_byte <= line_start_byte) {
                span_idx += 1;
            }

            var col_idx: usize = 0;
            var bi: usize = 0;
            while (bi < line_bytes.len) {
                const byte_off = line_start_byte + bi;
                const b = line_bytes[bi];
                const seq_len: usize = if (b < 0x80) 1 else (std.unicode.utf8ByteSequenceLength(b) catch 1);
                const cp: u21 = if (b == '\t')
                    ' '
                else if (b < 0x80)
                    b
                else if (bi + seq_len <= line_bytes.len)
                    (std.unicode.utf8Decode(line_bytes[bi .. bi + seq_len]) catch '?')
                else
                    '?';
                const repeat: usize = if (b == '\t') Buffer.nextTabStop(col_idx) else 1;

                // Resolve syntax group from viewport Tree-sitter spans (or Oil directory coloring)
                var group: theme_mod.HighlightGroup = .normal;
                if (slot.oil != null) {
                    const trimmed_oil = std.mem.trim(u8, line_bytes, " \t\r");
                    if (std.mem.eql(u8, trimmed_oil, "../")) {
                        group = .comment;
                    } else if (trimmed_oil.len > 0 and trimmed_oil[trimmed_oil.len - 1] == '/') {
                        group = .function;
                    }
                } else {
                    var si = span_idx;
                    while (si < self.hl_spans.items.len) : (si += 1) {
                        const sp = self.hl_spans.items[si];
                        if (sp.start_byte > byte_off) break;
                        if (byte_off >= sp.start_byte and byte_off < sp.end_byte) {
                            group = sp.group;
                        }
                    }
                }
                const syn = t.syntaxStyle(group);
                var cell_style = Style{
                    .fg = syn.fg,
                    .bg = row_bg,
                    .attrs = .{
                        .bold = syn.bold or (slot.oil != null and group == .function),
                        .italic = syn.italic,
                    },
                };

                // Search match highlight overlay (hlsearch) or active :s/.../.../c match
                while (sm_idx < self.search_matches.items.len and self.search_matches.items[sm_idx].end <= bi) {
                    sm_idx += 1;
                }
                if (sm_idx < self.search_matches.items.len) {
                    const sm = self.search_matches.items[sm_idx];
                    if (bi >= sm.start and bi < sm.end) {
                        cell_style.bg = t.search_bg;
                        cell_style.fg = t.search_fg;
                    }
                }
                if (self.sub_confirm) |*sc| {
                    if (byte_off >= sc.active_match.start and byte_off < sc.active_match.end) {
                        cell_style.bg = t.search_bg;
                        cell_style.fg = t.search_fg;
                        cell_style.attrs.bold = true;
                    }
                }

                // Visual selection overlay
                if (vr) |vrange| {
                    if (byte_off >= vrange.start and byte_off <= vrange.end) {
                        cell_style.bg = t.selection_bg;
                    }
                }

                // LSP diagnostic curly underline (libghostty SGR 4:3 + 58;2;r;g;b!)
                if (line_diag) |d| {
                    const d_sc = d.start_col;
                    const d_ec = if (d.end_line == line_idx and d.end_col > d_sc) d.end_col else d_sc + 1;
                    if (bi >= d_sc and bi < d_ec) {
                        cell_style.attrs.underline = .curly;
                        cell_style.ul = switch (d.severity) {
                            .err => t.diag_error,
                            .warn => t.diag_warn,
                            .info => t.diag_info,
                            .hint => t.diag_hint,
                        };
                    }
                }

                for (0..repeat) |_| {
                    if (col_idx >= slot.scroll_col) {
                        const sc = layout.gutter_width + @as(u16, @intCast(col_idx - slot.scroll_col));
                        if (sc < cols) {
                            self.renderer.setCell(screen_r, sc, cp, cell_style);
                        }
                    }
                    col_idx += 1;
                }
                bi += seq_len;
            }

            // Highlight empty lines in charwise Visual mode (shows selected newline cell)
            if (line_bytes.len == 0 and !is_vline_selected) {
                if (vr) |vrange| {
                    if (line_start_byte >= vrange.start and line_start_byte <= vrange.end and slot.scroll_col == 0 and layout.gutter_width < cols) {
                        self.renderer.setCell(screen_r, layout.gutter_width, ' ', .{ .fg = t.fg, .bg = t.selection_bg });
                    }
                }
            }

            // Inline virtual merge-conflict hint on `<<<<<<<` marker lines
            if (git_mark == .conflict_marker_ours) {
                const virt_start = layout.gutter_width + @as(u16, @intCast(@min(col_idx -| slot.scroll_col + 2, cols)));
                if (virt_start + 8 < cols) {
                    _ = self.renderer.drawText(
                        screen_r,
                        virt_start,
                        cols,
                        " [Space co:ours · ct:theirs · cb:both · c0:none · cc:menu]",
                        .{ .fg = t.status_dim_fg, .bg = row_bg, .attrs = .{ .italic = true } },
                    );
                }
            } else if (is_cur_line) {
                // Inline virtual diagnostic text on the active cursor line
                if (line_diag) |d| {
                    const virt_start = layout.gutter_width + @as(u16, @intCast(@min(col_idx -| slot.scroll_col + 3, cols)));
                    if (virt_start + 4 < cols) {
                        const dfg = if (d.severity == .err) t.diag_error else t.diag_warn;
                        _ = self.renderer.drawText(screen_r, virt_start, cols, "■ ", .{ .fg = dfg, .bg = row_bg });
                        _ = self.renderer.drawText(screen_r, virt_start + 2, cols, d.message, .{
                            .fg = dfg,
                            .bg = row_bg,
                            .attrs = .{ .italic = true },
                        });
                    }
                }
            }
        }

        // 2b. Render Secondary Multicursors (distinct high-contrast block/insert cursors)
        if (self.vim.extra_cursors.items.len > 0) {
            const mc_bg = switch (self.vim.mode) {
                .insert => t.mode_insert_bg,
                .replace => t.mode_replace_bg,
                else => t.mode_visual_bg,
            };
            const mc_style = Style{
                .fg = t.mode_fg,
                .bg = mc_bg,
                .attrs = .{ .bold = true },
            };
            for (self.vim.extra_cursors.items) |ec| {
                if (ec.pos == self.vim.cursor) continue;
                const ept = slot.buf.byteToPoint(ec.pos);
                if (ept.row < slot.scroll_row or ept.row >= slot.scroll_row + layout.editor_rows) continue;
                const evcol = slot.buf.byteToDisplayCol(ept.row, ept.col);
                if (evcol < slot.scroll_col) continue;
                const sc = layout.gutter_width + @as(u16, @intCast(evcol - slot.scroll_col));
                if (sc >= cols) continue;
                const sr: u16 = @intCast(ept.row - slot.scroll_row);
                const le = slot.buf.lineEnd(ept.row);
                const ch: u21 = if (ec.pos < le) blk: {
                    const raw_b = slot.buf.byteAt(ec.pos);
                    if (raw_b == '\t') break :blk ' ';
                    break :blk slot.buf.charAt(ec.pos);
                } else ' ';
                self.renderer.setCell(sr, sc, ch, mc_style);
            }
        }
        } // end `if (slot.image) ... else`

        // 3. Render Statusline
        self.renderStatusline(layout);

        // 4. Render Emacs-style Minibuffer or Echo Bar
        var mb_cursor_col: u16 = 0;
        var mb_cursor_row: u16 = layout.mb_start_row;
        if (self.minibuffer.isActive()) {
            const cpos = self.renderMinibuffer(layout);
            mb_cursor_row = cpos.row;
            mb_cursor_col = cpos.col;
        } else {
            self.renderEchoBar(layout);
        }

        // 5. Render Floating Image Preview, Hover, or Completion Popup
        if (!self.minibuffer.isActive()) {
            if (self.preview_image) |*pimg| {
                if (layout.editor_rows >= 6 and cols >= 16) {
                    const box_w: u16 = @max(@min((cols * 4) / 5, cols -| 4), 12);
                    const box_h: u16 = @max(@min((layout.editor_rows * 4) / 5, layout.editor_rows -| 2), 5);
                    const box_c: u16 = (cols -| box_w) / 2;
                    const box_r: u16 = (layout.editor_rows -| box_h) / 2;
                    self.renderer.fillRect(box_r, box_c, box_h, box_w, .{ .fg = t.fg, .bg = t.popup_bg });
                    var pbuf: [200]u8 = undefined;
                    const base_name = std.fs.path.basename(pimg.path);
                    const title = std.fmt.bufPrint(&pbuf, " ▣ {s} ({s} {d}×{d} · {d}%) [Esc close · +/_ zoom]", .{
                        base_name,
                        pimg.format.label(),
                        pimg.width,
                        pimg.height,
                        pimg.zoom_pct,
                    }) catch " Image Preview ";
                    _ = self.renderer.drawText(box_r, box_c, box_c + box_w, title, .{
                        .fg = t.minibuffer_prompt,
                        .bg = t.popup_bg,
                        .attrs = .{ .bold = true },
                    });
                    desired_gfx_img = pimg;
                    desired_gfx_rect = kitty_gfx.computePlacement(
                        pimg.width,
                        pimg.height,
                        box_r + 1,
                        box_c + 1,
                        box_h -| 2,
                        box_w -| 2,
                        cols,
                        self.renderer.rows,
                        self.win_xpixel,
                        self.win_ypixel,
                        pimg.zoom_pct,
                    );
                }
            } else if (self.hover_text) |ht| {
                self.renderHoverPopup(layout, ht);
            } else if (self.comp_active and self.completions.items.len > 0) {
                self.renderCompletionPopup(layout, cur_pt);
            }
        }

        // 6. Compute final terminal cursor position & shape and flush single Synchronized Output frame
        var cursor_row: u16 = 0;
        var cursor_col: u16 = 0;
        var cursor_shape: terminal.CursorShape = self.vim.mode.cursorShape();
        var cursor_visible = true;

        if (self.minibuffer.isActive()) {
            cursor_row = mb_cursor_row;
            cursor_col = mb_cursor_col;
            cursor_shape = .bar;
        } else if (slot.image != null or self.preview_image != null) {
            cursor_visible = false;
        } else {
            const cur_vcol = slot.buf.byteToDisplayCol(cur_pt.row, cur_pt.col);
            cursor_row = @intCast(cur_pt.row -| slot.scroll_row);
            cursor_col = layout.gutter_width + @as(u16, @intCast(cur_vcol -| slot.scroll_col));
            if (cursor_row >= layout.editor_rows) cursor_visible = false;
        }

        try self.renderer.present(posix.STDOUT_FILENO, cursor_row, cursor_col, cursor_shape, cursor_visible);

        // 7. Synchronize Kitty Graphics Protocol image placement with rendered text frame
        try self.syncKittyGraphics(desired_gfx_img, desired_gfx_rect, had_force_full);
    }

    fn syncKittyGraphics(
        self: *Editor,
        desired_img: ?*const kitty_gfx.LoadedImage,
        desired_rect: ?kitty_gfx.PlacementRect,
        force_redraw: bool,
    ) !void {
        if (desired_img == null or desired_rect == null) {
            if (self.active_gfx_id != 0) {
                self.gfx_out_buf.clearRetainingCapacity();
                try kitty_gfx.appendDeleteAll(self.allocator, &self.gfx_out_buf);
                try terminal.writeAllFd(posix.STDOUT_FILENO, self.gfx_out_buf.items);
                self.active_gfx_id = 0;
                self.active_gfx_rect = null;
            }
            return;
        }

        const img = desired_img.?;
        const rect = desired_rect.?;
        const same = (self.active_gfx_id == img.id) and
            (self.active_gfx_rect != null and self.active_gfx_rect.?.eql(rect)) and
            !force_redraw;
        if (same) return;

        self.gfx_out_buf.clearRetainingCapacity();
        try self.gfx_out_buf.appendSlice(self.allocator, "\x1b[?2026h\x1b[?25l");
        try kitty_gfx.appendDeleteAll(self.allocator, &self.gfx_out_buf);
        try kitty_gfx.appendTransmitAndDisplayPng(self.allocator, &self.gfx_out_buf, img.id, img.png_bytes, rect);
        try self.gfx_out_buf.appendSlice(self.allocator, "\x1b[?2026l");
        try terminal.writeAllFd(posix.STDOUT_FILENO, self.gfx_out_buf.items);

        self.active_gfx_id = img.id;
        self.active_gfx_rect = rect;
    }

    fn renderStatusline(self: *Editor, layout: Layout) void {
        const t = self.theme;
        const cols = self.renderer.cols;
        const row = layout.status_row;
        const slot = self.currentSlot();
        const pt = slot.buf.byteToPoint(self.vim.cursor);

        self.renderer.fillRect(row, 0, 1, cols, .{ .fg = t.status_fg, .bg = t.status_bg });

        const mode_bg = if (self.minibuffer.isActive())
            t.mode_command_bg
        else switch (self.vim.mode) {
            .normal => t.mode_normal_bg,
            .insert => t.mode_insert_bg,
            .visual, .visual_line => t.mode_visual_bg,
            .replace => t.mode_replace_bg,
        };
        const mode_label = if (self.minibuffer.isActive()) "MINIBUFFER" else self.vim.mode.label();

        var mbuf: [24]u8 = undefined;
        const badge = std.fmt.bufPrint(&mbuf, " {s} ", .{mode_label}) catch " NORMAL ";
        var c = self.renderer.drawText(row, 0, cols, badge, .{
            .fg = t.mode_fg,
            .bg = mode_bg,
            .attrs = .{ .bold = true },
        });

        // Multicursor status badge (e.g. `3C`, `3C FOLLOW`, `1C PIN`)
        if (self.vim.hasExtraCursors()) {
            const uc = self.vim.uniqueCursorCount();
            var mcbuf: [32]u8 = undefined;
            const mc_label = if (self.vim.follow_mode)
                (std.fmt.bufPrint(&mcbuf, " {d}C FOLLOW ", .{uc}) catch " MC ")
            else if (uc == 1 and self.vim.hasPinnedPrimary())
                " 1C PIN "
            else
                (std.fmt.bufPrint(&mcbuf, " {d}C ", .{uc}) catch " MC ");
            c = self.renderer.drawText(row, c, cols, mc_label, .{
                .fg = t.mode_fg,
                .bg = t.mode_visual_bg,
                .attrs = .{ .bold = true },
            });
        }

        var fbuf: [256]u8 = undefined;
        const fname = std.fmt.bufPrint(&fbuf, " {s}{s}", .{
            slot.displayName(),
            if (slot.buf.dirty) " [+]" else "",
        }) catch "";
        c = self.renderer.drawText(row, c, cols, fname, .{ .fg = t.status_fg, .bg = t.status_bg, .attrs = .{ .bold = slot.buf.dirty } });

        // Grapple tag indicator (e.g. `◈ h`) when active file is grappled
        if (slot.oil == null) {
            if (slot.abs_path) |ap| {
                if (self.grapple.findByPath(ap)) |gidx| {
                    var gbuf: [24]u8 = undefined;
                    const gstr = if (grapple_mod.slotChar(gidx)) |sc|
                        (std.fmt.bufPrint(&gbuf, "  ◈ {c}", .{sc}) catch "")
                    else
                        "  ◈";
                    c = self.renderer.drawText(row, c, cols, gstr, .{
                        .fg = t.mode_normal_bg,
                        .bg = t.status_bg,
                        .attrs = .{ .bold = true },
                    });
                }
            }
        }

        // Git branch + file staged/committed/modified/conflict status in statusline
        if (self.git.isRepo() and self.git.branch.len > 0) {
            var bbuf: [96]u8 = undefined;
            const bstr = if (self.git.ahead > 0 and self.git.behind > 0)
                (std.fmt.bufPrint(&bbuf, "  ⎇ {s} ↑{d}↓{d}{s}", .{
                    self.git.branch,
                    self.git.ahead,
                    self.git.behind,
                    if (self.git.in_merge) " MERGE" else if (self.git.in_rebase) " REBASE" else "",
                }) catch "")
            else if (self.git.ahead > 0)
                (std.fmt.bufPrint(&bbuf, "  ⎇ {s} ↑{d}{s}", .{
                    self.git.branch,
                    self.git.ahead,
                    if (self.git.in_merge) " MERGE" else if (self.git.in_rebase) " REBASE" else "",
                }) catch "")
            else if (self.git.behind > 0)
                (std.fmt.bufPrint(&bbuf, "  ⎇ {s} ↓{d}{s}", .{
                    self.git.branch,
                    self.git.behind,
                    if (self.git.in_merge) " MERGE" else if (self.git.in_rebase) " REBASE" else "",
                }) catch "")
            else
                (std.fmt.bufPrint(&bbuf, "  ⎇ {s}{s}", .{
                    self.git.branch,
                    if (self.git.in_merge) " MERGE" else if (self.git.in_rebase) " REBASE" else "",
                }) catch "");
            c = self.renderer.drawText(row, c, cols, bstr, .{
                .fg = if (self.git.in_merge or self.git.in_rebase) t.diag_error else t.syn_function,
                .bg = t.status_bg,
                .attrs = .{ .bold = self.git.in_merge or self.git.in_rebase },
            });

            if (slot.oil == null) {
                const fstate = self.git.fileState(slot.abs_path);
                if (fstate != .not_in_repo) {
                    var sbuf: [24]u8 = undefined;
                    const sstr = std.fmt.bufPrint(&sbuf, " [{s}]", .{fstate.badge()}) catch "";
                    const sfg = switch (fstate) {
                        .committed => t.status_dim_fg,
                        .staged => t.git_added,
                        .modified, .staged_and_modified, .untracked => t.git_modified,
                        .conflict, .deleted => t.git_deleted,
                        .not_in_repo => t.status_dim_fg,
                    };
                    c = self.renderer.drawText(row, c, cols, sstr, .{
                        .fg = sfg,
                        .bg = t.status_bg,
                        .attrs = .{ .bold = (fstate == .staged or fstate == .conflict) },
                    });
                }
            }
        }
        if (slot.git_conflicts.items.len > 0) {
            var cbuf: [32]u8 = undefined;
            const cstr = std.fmt.bufPrint(&cbuf, "  !{d} CONFLICT{s}", .{
                slot.git_conflicts.items.len,
                if (slot.git_conflicts.items.len == 1) "" else "S",
            }) catch "";
            c = self.renderer.drawText(row, c, cols, cstr, .{
                .fg = t.diag_error,
                .bg = t.status_bg,
                .attrs = .{ .bold = true },
            });
        }

        // Diagnostics count for current buffer
        var errs: usize = 0;
        var warns: usize = 0;
        if (slot.uri) |uri| {
            for (self.lsp.diagnostics.items) |d| {
                if (!std.mem.eql(u8, d.uri, uri)) continue;
                if (d.severity == .err) errs += 1 else if (d.severity == .warn) warns += 1;
            }
        }
        if (errs > 0 or warns > 0) {
            var dbuf: [48]u8 = undefined;
            const dstr = std.fmt.bufPrint(&dbuf, "  E:{d} W:{d}", .{ errs, warns }) catch "";
            c = self.renderer.drawText(row, c, cols, dstr, .{
                .fg = if (errs > 0) t.diag_error else t.diag_warn,
                .bg = t.status_bg,
                .attrs = .{ .bold = true },
            });
        }

        // Right-aligned info: lang/IMG, [TS], [LSP], theme, pos
        const cur_vcol = slot.buf.byteToDisplayCol(pt.row, pt.col);
        const total_lines = slot.buf.lineCount();
        const pct: usize = if (total_lines <= 1) 100 else ((@as(usize, pt.row) + 1) * 100) / total_lines;
        var rbuf: [160]u8 = undefined;
        const rstr = if (slot.image) |im|
            (std.fmt.bufPrint(&rbuf, " IMG [{s}] · {d}×{d} · {d}% · {s} ", .{
                im.format.label(),
                im.width,
                im.height,
                im.zoom_pct,
                t.name,
            }) catch "")
        else
            (std.fmt.bufPrint(&rbuf, " {s}{s}{s} · {s} · {d}:{d} ({d}%) ", .{
                if (slot.oil != null) "OIL" else slot.hl.lang_id.displayName(),
                if (slot.hl.using_treesitter) " [TS]" else "",
                if (self.lsp.initialized and slot.oil == null) " [LSP]" else "",
                t.name,
                pt.row + 1,
                cur_vcol + 1,
                pct,
            }) catch "");
        if (rstr.len < cols and cols - @as(u16, @intCast(rstr.len)) > c) {
            const rx = cols - @as(u16, @intCast(rstr.len));
            _ = self.renderer.drawText(row, rx, cols, rstr, .{ .fg = t.status_dim_fg, .bg = t.status_bg });
        }
    }

    fn renderMinibuffer(self: *Editor, layout: Layout) struct { row: u16, col: u16 } {
        const t = self.theme;
        const cols = self.renderer.cols;
        const mb = &self.minibuffer;

        // Candidate list sits above the prompt row (bottom row = prompt, Emacs Vertico style!)
        const list_rows = layout.mb_rows -| 1;
        const prompt_row = layout.mb_start_row + list_rows;

        if (list_rows > 0) {
            if (mb.selected < mb.scroll) {
                mb.scroll = mb.selected;
            } else if (mb.selected >= mb.scroll + list_rows) {
                mb.scroll = mb.selected - list_rows + 1;
            }

            var r: u16 = 0;
            while (r < list_rows) : (r += 1) {
                const sr = layout.mb_start_row + r;
                const idx = mb.scroll + r;
                const is_sel = (idx == mb.selected);
                const bg = if (is_sel) t.minibuffer_sel_bg else t.minibuffer_bg;
                self.renderer.fillRect(sr, 0, 1, cols, .{ .fg = t.fg, .bg = bg });

                if (idx >= mb.candidates.items.len) continue;
                const cand = mb.candidates.items[idx];

                if (is_sel) {
                    _ = self.renderer.drawText(sr, 0, 2, "▸ ", .{ .fg = t.minibuffer_prompt, .bg = bg, .attrs = .{ .bold = true } });
                }

                // Slot/action letter badge for grapple/git_conflict (`[h]`/`[o]`), severity badge for quickfix, or git status badge
                var col: u16 = 2;
                if (mb.kind == .grapple or mb.kind == .git_conflict) {
                    var sbuf: [4]u8 = .{ '[', cand.badge[0], ']', ' ' };
                    col = self.renderer.drawText(sr, col, cols, &sbuf, .{
                        .fg = if (cand.badge[0] == '!') t.diag_error else t.minibuffer_prompt,
                        .bg = bg,
                        .attrs = .{ .bold = true },
                    });
                } else if (mb.kind == .git_branches) {
                    if (cand.badge[0] == '*') {
                        self.renderer.setCell(sr, col, '*', .{ .fg = t.git_added, .bg = bg, .attrs = .{ .bold = true } });
                    }
                    col += 2;
                } else if (mb.kind == .quickfix) {
                    if (cand.badge[0] != ' ') {
                        const qfg = switch (cand.badge[0]) {
                            'E' => t.diag_error,
                            'W' => t.diag_warn,
                            'I' => t.diag_info,
                            'N' => t.diag_hint,
                            else => t.gutter_fg,
                        };
                        self.renderer.setCell(sr, col, cand.badge[0], .{ .fg = qfg, .bg = bg, .attrs = .{ .bold = true } });
                        col += 2;
                    }
                } else if (cand.badge[0] != ' ' or cand.badge[1] != ' ') {
                    const is_conf = cand.badge[0] == 'U' or cand.badge[1] == 'U';
                    const bfg = if (is_conf)
                        t.diag_error
                    else if (cand.badge[0] == '?' or cand.badge[1] == '?' or cand.badge[0] == 'A')
                        t.git_added
                    else if (cand.badge[0] == 'D' or cand.badge[1] == 'D')
                        t.git_deleted
                    else if (cand.badge[0] != ' ' and cand.badge[1] == ' ')
                        t.git_added
                    else
                        t.git_modified;
                    self.renderer.setCell(sr, col, cand.badge[0], .{ .fg = bfg, .bg = bg, .attrs = .{ .bold = true } });
                    self.renderer.setCell(sr, col + 1, cand.badge[1], .{ .fg = bfg, .bg = bg, .attrs = .{ .bold = true } });
                    col += 3;
                }

                const label_end = self.renderer.drawText(sr, col, cols, cand.label, .{
                    .fg = if (is_sel) t.minibuffer_sel_fg else t.fg,
                    .bg = bg,
                    .attrs = .{ .bold = is_sel },
                });

                if (cand.detail.len > 0 and label_end + 3 < cols) {
                    _ = self.renderer.drawText(sr, label_end + 2, cols, cand.detail, .{
                        .fg = t.minibuffer_dim_fg,
                        .bg = bg,
                    });
                }
            }
        }

        // Prompt row
        self.renderer.fillRect(prompt_row, 0, 1, cols, .{ .fg = t.fg, .bg = t.minibuffer_bg });
        const prefix = mb.promptPrefix(self.fff_finder.using_fff);
        const input_start = self.renderer.drawText(prompt_row, 0, cols, prefix, .{
            .fg = t.minibuffer_prompt,
            .bg = t.minibuffer_bg,
            .attrs = .{ .bold = true },
        });
        _ = self.renderer.drawText(prompt_row, input_start, cols, mb.input.items, .{
            .fg = t.fg,
            .bg = t.minibuffer_bg,
        });

        // Right-aligned match counter & hint
        var cbuf: [96]u8 = undefined;
        const hint = switch (mb.kind) {
            .find_file => std.fmt.bufPrint(&cbuf, " {d}/{d} · C-n/C-p · C-q qf · C-g cancel ", .{ mb.total_matched, mb.total_indexed }) catch "",
            .live_grep => std.fmt.bufPrint(&cbuf, " {d} hits · C-q -> Quickfix · C-g cancel ", .{mb.total_matched}) catch "",
            .grapple => if (self.grapple.entries.items.len == 0)
                " 0 tagged · Space m to grapple · C-g cancel "
            else
                (std.fmt.bufPrint(&cbuf, " {d}/{d} · M-d untag · M-j/k move · C-g cancel ", .{ mb.total_matched, mb.total_indexed }) catch ""),
            .quickfix => if (self.quickfix.entries.items.len == 0)
                " 0 entries · C-q from grep/fff or :make · C-g cancel "
            else
                (std.fmt.bufPrint(&cbuf, " [{s}] {d}/{d} · M-d drop · C-g cancel ", .{ self.quickfix.title, mb.total_matched, mb.total_indexed }) catch ""),
            .git_status => if (self.git.status_entries.items.len == 0)
                " working tree clean · C-g cancel "
            else
                (std.fmt.bufPrint(&cbuf, " {d}/{d} · M-s stage/unstage · M-c commit · M-r discard · C-q qf ", .{ mb.total_matched, mb.total_indexed }) catch ""),
            .git_branches => std.fmt.bufPrint(&cbuf, " {d}/{d} branches · Enter switch · C-g cancel ", .{ mb.total_matched, mb.total_indexed }) catch "",
            .git_log => std.fmt.bufPrint(&cbuf, " {d}/{d} commits · Enter inspect · C-g cancel ", .{ mb.total_matched, mb.total_indexed }) catch "",
            .git_commit => std.fmt.bufPrint(&cbuf, " {d} staged · Enter commit · C-g cancel ", .{self.git.stagedCount()}) catch "",
            .git_conflict => if (self.conflict_menu_block != null)
                " Enter resolve · u to undo · C-g cancel "
            else if (self.currentSlot().git_conflicts.items.len == 0)
                " 0 conflicts in buffer · C-g cancel "
            else
                (std.fmt.bufPrint(&cbuf, " {d} conflict(s) · Enter jump · C-g cancel ", .{self.currentSlot().git_conflicts.items.len}) catch ""),
            .theme_picker => " live preview · Enter apply · C-g revert ",
            else => " C-n/C-p nav · C-g cancel ",
        };
        if (hint.len < cols and cols - @as(u16, @intCast(hint.len)) > input_start + mb.input.items.len + 2) {
            _ = self.renderer.drawText(prompt_row, cols - @as(u16, @intCast(hint.len)), cols, hint, .{
                .fg = t.minibuffer_dim_fg,
                .bg = t.minibuffer_bg,
            });
        }

        return .{
            .row = prompt_row,
            .col = @min(input_start + @as(u16, @intCast(mb.cursor)), cols -| 1),
        };
    }

    fn renderEchoBar(self: *Editor, layout: Layout) void {
        const t = self.theme;
        const cols = self.renderer.cols;
        const row = layout.mb_start_row;
        self.renderer.fillRect(row, 0, 1, cols, .{ .fg = t.fg, .bg = t.bg });

        if (self.sub_confirm) |*sc| {
            var pbuf: [256]u8 = undefined;
            const prompt = std.fmt.bufPrint(&pbuf, "replace with '{s}' (y/n/a/q/l)?", .{sc.replacement}) catch "replace (y/n/a/q/l)?";
            _ = self.renderer.drawText(row, 0, cols, prompt, .{
                .fg = t.minibuffer_prompt,
                .bg = t.bg,
                .attrs = .{ .bold = true },
            });
            return;
        }

        if (self.status_msg_len > 0) {
            _ = self.renderer.drawText(row, 0, cols, self.status_msg[0..self.status_msg_len], .{
                .fg = if (self.status_is_error) t.diag_error else t.fg,
                .bg = t.bg,
            });
        }
    }

    fn renderHoverPopup(self: *Editor, layout: Layout, text: []const u8) void {
        const t = self.theme;
        const cols = self.renderer.cols;
        const max_w: u16 = @min(@as(u16, 76), cols -| 4);
        const max_h: u16 = @min(@as(u16, 12), layout.editor_rows -| 2);
        if (max_w < 10 or max_h < 3) return;

        const start_r: u16 = 1;
        const start_c: u16 = cols -| max_w -| 2;
        self.renderer.fillRect(start_r, start_c, max_h, max_w, .{ .fg = t.fg, .bg = t.popup_bg });
        _ = self.renderer.drawText(start_r, start_c + 1, start_c + max_w - 1, "LSP Hover (Esc/q to close)", .{
            .fg = t.popup_border,
            .bg = t.popup_bg,
            .attrs = .{ .bold = true },
        });

        var it = std.mem.splitScalar(u8, text, '\n');
        var r: u16 = 1;
        while (it.next()) |line| {
            if (r >= max_h) break;
            _ = self.renderer.drawText(start_r + r, start_c + 1, start_c + max_w - 1, line, .{
                .fg = t.fg,
                .bg = t.popup_bg,
            });
            r += 1;
        }
    }

    fn renderCompletionPopup(self: *Editor, layout: Layout, cur_pt: @import("buffer.zig").Point) void {
        const t = self.theme;
        const cols = self.renderer.cols;
        const slot = self.currentSlot();
        const cur_sr: u16 = @intCast(cur_pt.row -| slot.scroll_row);
        const cur_vcol = slot.buf.byteToDisplayCol(cur_pt.row, cur_pt.col);
        const cur_sc: u16 = layout.gutter_width + @as(u16, @intCast(cur_vcol -| slot.scroll_col));

        const pop_h: u16 = @min(@as(u16, @intCast(self.completions.items.len)), 8);
        const pop_w: u16 = @min(@as(u16, 48), cols -| 2);
        const start_r: u16 = if (cur_sr + 1 + pop_h <= layout.editor_rows) cur_sr + 1 else cur_sr -| pop_h;
        const start_c: u16 = @min(cur_sc, cols -| pop_w);

        var r: u16 = 0;
        while (r < pop_h) : (r += 1) {
            const it = self.completions.items[r];
            const is_sel = (r == self.comp_selected);
            const bg = if (is_sel) t.minibuffer_sel_bg else t.popup_bg;
            self.renderer.fillRect(start_r + r, start_c, 1, pop_w, .{ .fg = t.fg, .bg = bg });
            const end_c = self.renderer.drawText(start_r + r, start_c + 1, start_c + pop_w - 1, it.label, .{
                .fg = if (is_sel) t.minibuffer_sel_fg else t.fg,
                .bg = bg,
                .attrs = .{ .bold = is_sel },
            });
            if (it.detail.len > 0 and end_c + 2 < start_c + pop_w - 1) {
                _ = self.renderer.drawText(start_r + r, end_c + 2, start_c + pop_w - 1, it.detail, .{
                    .fg = t.minibuffer_dim_fg,
                    .bg = bg,
                });
            }
        }
    }
};
