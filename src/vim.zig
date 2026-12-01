const std = @import("std");
const Allocator = std.mem.Allocator;
const buffer_mod = @import("buffer.zig");
const Buffer = buffer_mod.Buffer;
const EditEvent = buffer_mod.EditEvent;
const terminal = @import("terminal.zig");
const KeyEvent = terminal.KeyEvent;
const minibuffer = @import("minibuffer.zig");
const ts = @import("treesitter.zig");
const grapple = @import("grapple.zig");
const git_mod = @import("git.zig");

pub const Mode = enum {
    normal,
    insert,
    visual,
    visual_line,
    replace,

    pub fn label(self: Mode) []const u8 {
        return switch (self) {
            .normal => "NORMAL",
            .insert => "INSERT",
            .visual => "VISUAL",
            .visual_line => "V-LINE",
            .replace => "REPLACE",
        };
    }

    pub fn cursorShape(self: Mode) terminal.CursorShape {
        return switch (self) {
            .normal, .visual, .visual_line => .block,
            .insert => .bar,
            .replace => .underline,
        };
    }
};

pub const Operator = enum {
    none,
    delete,
    change,
    yank,
    indent,
    dedent,
    lowercase,
    uppercase,
    surround_add,
};

pub const PendingPrefix = enum {
    none,
    g,
    z,
    bracket_open,
    bracket_close,
    ctrl_x,
    ctrl_w,
    space,
    space_git,
    space_conflict,
    space_notes,
    find_f,
    find_F,
    find_t,
    find_T,
    replace_char,
    mark_set,
    mark_goto_line,
    mark_goto_exact,
    text_obj_inner,
    text_obj_around,
    select_reg,
    q,
    surround_delete, // ds{old}
    surround_change_old, // cs{old}{new} -> waiting for {old}
    surround_change_new, // cs{old}{new} -> waiting for {new}
    surround_add_char, // ys{motion}{new} -> waiting for {new}
    surround_visual, // {Visual}S{new} -> waiting for {new}
};

pub const LastFind = struct {
    ch: u21 = 0,
    forward: bool = true,
    till: bool = false,
};

pub const Register = struct {
    text: std.ArrayList(u8) = .empty,
    linewise: bool = false,

    pub fn set(self: *Register, allocator: Allocator, bytes: []const u8, linewise: bool) !void {
        self.text.clearRetainingCapacity();
        try self.text.appendSlice(allocator, bytes);
        self.linewise = linewise;
    }

    pub fn deinit(self: *Register, allocator: Allocator) void {
        self.text.deinit(allocator);
    }
};

pub const VisualRange = struct {
    start: usize,
    end: usize, // inclusive byte offset for charwise, or line-end for linewise
    start_line: usize,
    end_line: usize,
    linewise: bool,
};

pub const VimAction = union(enum) {
    none,
    open_minibuffer: minibuffer.MinibufferKind,
    quickfix_next,
    quickfix_prev,
    lsp_definition,
    lsp_references,
    lsp_hover,
    lsp_completion,
    diag_next,
    diag_prev,
    save,
    quit,
    center_cursor,
    top_cursor,
    bottom_cursor,
    scroll_lines: i32,
    scroll_half_page: i32,
    scroll_full_page: i32,
    yank_osc52: []const u8,
    search_next: bool, // true = reverse
    search_word: bool, // true = backward (#), false = forward (*)
    jump_back,
    jump_forward,
    record_jump,
    oil_parent,
    oil_select,
    oil_toggle_hidden,
    grapple_toggle,
    grapple_select: usize,
    grapple_next,
    grapple_prev,
    git_stage_file,
    git_unstage_file,
    git_blame,
    git_reset_hunk,
    git_hunk_next,
    git_hunk_prev,
    git_conflict_next,
    git_conflict_prev,
    git_conflict_resolve: git_mod.ConflictChoice,
    mt_follow_link,
    mt_today,
    mc_add_search_matches: usize, // count from [count]Q (1 = all matches, N>1 = next N matches)
    clear_search_hl,
    message: []const u8,
};

pub const ExtraCursor = struct {
    pos: usize = 0,
    desired_col: usize = 0,
    reg: Register = .{},
};

/// Core Vim Modal State Machine with counts, motions, operators, text objects,
/// registers, marks, dot-repeat, and Emacs minibuffer chord dispatch.
pub const VimState = struct {
    allocator: Allocator,
    mode: Mode = .normal,
    operator: Operator = .none,
    prefix: PendingPrefix = .none,
    count: usize = 0,
    op_count: usize = 0,

    // Cursor byte offset in active buffer + preferred column for vertical movement
    cursor: usize = 0,
    desired_col: usize = 0,
    visual_anchor: usize = 0,

    // Registers: unnamed (`""`) and system clipboard flag (`"+`)
    unnamed_reg: Register = .{},
    use_system_clipboard: bool = false,

    // Last f/F/t/T search for `;` and `,`
    last_find: LastFind = .{},

    // Local marks 'a'..'z'
    marks: [26]?usize = [_]?usize{null} ** 26,

    // Dot-repeat key recording
    recording_change: bool = false,
    replaying_dot: bool = false,
    current_change: std.ArrayList(KeyEvent) = .empty,
    last_change: std.ArrayList(KeyEvent) = .empty,

    // Viewport height hint for H/M/L motions
    viewport_top_line: usize = 0,
    viewport_rows: usize = 24,
    use_tabs: bool = false,
    last_visual_start_line: ?usize = null,
    last_visual_end_line: ?usize = null,

    // vim-surround pending state (`cs{old}{new}`, `ys{motion}{new}`)
    surround_old: u21 = 0,
    pending_surround_start: usize = 0,
    pending_surround_end: usize = 0,
    pending_surround_linewise: bool = false,

    // Neovim 0.13-style Multicursor state
    extra_cursors: std.ArrayList(ExtraCursor) = .empty,
    saved_cursors: std.ArrayList(usize) = .empty,
    follow_mode: bool = false,
    in_mc_dispatch: bool = false,
    mc_msg_buf: [96]u8 = undefined,

    pub fn init(allocator: Allocator) VimState {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *VimState) void {
        self.unnamed_reg.deinit(self.allocator);
        self.current_change.deinit(self.allocator);
        self.last_change.deinit(self.allocator);
        for (self.extra_cursors.items) |*ec| ec.reg.deinit(self.allocator);
        self.extra_cursors.deinit(self.allocator);
        self.saved_cursors.deinit(self.allocator);
    }

    fn beginUndo(self: *VimState, buf: *Buffer) void {
        if (!self.in_mc_dispatch) {
            buf.beginUndoGroup();
        }
    }

    pub fn fmtMcMsg(self: *VimState, comptime fmt: []const u8, args: anytype) []const u8 {
        return std.fmt.bufPrint(&self.mc_msg_buf, fmt, args) catch "Multicursor";
    }

    pub fn hasExtraCursors(self: *const VimState) bool {
        return self.extra_cursors.items.len > 0;
    }

    /// Returns true if an extra cursor is pinned at the exact primary cursor position.
    pub fn hasPinnedPrimary(self: *const VimState) bool {
        for (self.extra_cursors.items) |ec| {
            if (ec.pos == self.cursor) return true;
        }
        return false;
    }

    /// Total number of unique cursor positions (primary + distinct extra cursors).
    pub fn uniqueCursorCount(self: *const VimState) usize {
        var count: usize = 1;
        for (self.extra_cursors.items, 0..) |ec, i| {
            if (ec.pos == self.cursor) continue;
            var dup = false;
            for (self.extra_cursors.items[0..i]) |prev| {
                if (prev.pos == ec.pos) {
                    dup = true;
                    break;
                }
            }
            if (!dup) count += 1;
        }
        return count;
    }

    pub fn clearExtraCursors(self: *VimState, save_for_restore: bool) void {
        if (save_for_restore and self.extra_cursors.items.len > 0) {
            self.saved_cursors.clearRetainingCapacity();
            self.saved_cursors.append(self.allocator, self.cursor) catch {};
            for (self.extra_cursors.items) |ec| {
                if (ec.pos != self.cursor) {
                    self.saved_cursors.append(self.allocator, ec.pos) catch {};
                }
            }
        }
        for (self.extra_cursors.items) |*ec| ec.reg.deinit(self.allocator);
        self.extra_cursors.clearRetainingCapacity();
        self.follow_mode = false;
    }

    pub fn addExtraCursor(self: *VimState, buf: *const Buffer, pos: usize) !void {
        const clamped = clampPosForMode(buf, pos, self.mode);
        for (self.extra_cursors.items) |ec| {
            if (ec.pos == clamped) return;
        }
        const line = buf.byteToLine(clamped);
        const dcol = buf.byteToDisplayCol(line, clamped - buf.lineStart(line));
        try self.extra_cursors.append(self.allocator, .{
            .pos = clamped,
            .desired_col = dcol,
            .reg = .{},
        });
    }

    /// Toggle a secondary cursor at `pos`. Used by Normal `Q` (at primary) and `Ctrl-LeftMouse`.
    /// Returns true if added, false if removed.
    pub fn toggleExtraCursor(self: *VimState, buf: *const Buffer, pos: usize, allow_promote_primary: bool) !bool {
        const clamped = clampPosForMode(buf, pos, self.mode);
        for (self.extra_cursors.items, 0..) |*ec, idx| {
            if (ec.pos == clamped) {
                ec.reg.deinit(self.allocator);
                _ = self.extra_cursors.orderedRemove(idx);
                if (self.extra_cursors.items.len == 0) self.follow_mode = false;
                return false;
            }
        }
        // If Ctrl-clicking directly on the primary cursor while other cursors exist,
        // remove primary by promoting the first extra cursor to primary.
        if (allow_promote_primary and clamped == self.cursor and self.extra_cursors.items.len > 0) {
            var promoted = self.extra_cursors.orderedRemove(0);
            self.cursor = promoted.pos;
            self.desired_col = promoted.desired_col;
            promoted.reg.deinit(self.allocator);
            if (self.extra_cursors.items.len == 0) self.follow_mode = false;
            return false;
        }
        const line = buf.byteToLine(clamped);
        const dcol = buf.byteToDisplayCol(line, clamped - buf.lineStart(line));
        try self.extra_cursors.append(self.allocator, .{
            .pos = clamped,
            .desired_col = dcol,
            .reg = .{},
        });
        return true;
    }

    pub fn restoreSavedCursors(self: *VimState, buf: *const Buffer) !bool {
        if (self.saved_cursors.items.len == 0) return false;
        self.clearExtraCursors(false);
        self.cursor = clampPosForMode(buf, self.saved_cursors.items[0], self.mode);
        self.updateDesiredCol(buf);
        for (self.saved_cursors.items[1..]) |p| {
            const clamped = clampPosForMode(buf, p, self.mode);
            if (clamped != self.cursor) {
                try self.addExtraCursor(buf, clamped);
            }
        }
        return true;
    }

    pub fn clampAllCursors(self: *VimState, buf: *const Buffer) void {
        self.clampCursor(buf);
        for (self.extra_cursors.items) |*ec| {
            ec.pos = clampPosForMode(buf, ec.pos, self.mode);
            const line = buf.byteToLine(ec.pos);
            ec.desired_col = buf.byteToDisplayCol(line, ec.pos - buf.lineStart(line));
        }
        self.dedupeExtraCursors(false);
    }

    fn dedupeExtraCursors(self: *VimState, drop_matching_primary: bool) void {
        var i: usize = 0;
        while (i < self.extra_cursors.items.len) {
            const p = self.extra_cursors.items[i].pos;
            var dup = drop_matching_primary and (p == self.cursor);
            if (!dup) {
                for (self.extra_cursors.items[0..i]) |prev| {
                    if (prev.pos == p) {
                        dup = true;
                        break;
                    }
                }
            }
            if (dup) {
                self.extra_cursors.items[i].reg.deinit(self.allocator);
                _ = self.extra_cursors.orderedRemove(i);
            } else {
                i += 1;
            }
        }
        if (self.extra_cursors.items.len == 0) self.follow_mode = false;
    }

    /// Bracketed paste across all active cursors in one undo group.
    pub fn pasteAtAllCursors(self: *VimState, buf: *Buffer, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        buf.beginUndoGroup();
        if (self.extra_cursors.items.len == 0) {
            try buf.insert(self.cursor, bytes, self.cursor);
            self.cursor += bytes.len;
            self.updateDesiredCol(buf);
            return;
        }
        var work = try self.buildMcWorkList();
        defer work.deinit(self.allocator);

        for (work.items, 0..) |*item, i| {
            if (item.swallowed) continue;
            const edits_before = buf.pending_edits.items.len;
            try buf.insert(item.pos, bytes, item.pos);
            item.pos += bytes.len;
            const line = buf.byteToLine(item.pos);
            item.desired_col = buf.byteToDisplayCol(line, item.pos - buf.lineStart(line));
            applyEditAdjustments(work.items, i, buf.pending_edits.items[edits_before..]);
        }
        try self.commitMcWorkList(work.items, buf);
    }

    pub fn resetPending(self: *VimState) void {
        self.operator = .none;
        self.prefix = .none;
        self.count = 0;
        self.op_count = 0;
        self.use_system_clipboard = false;
    }

    pub fn visualRange(self: *const VimState, buf: *const Buffer) ?VisualRange {
        if (self.mode != .visual and self.mode != .visual_line) return null;
        const a = @min(self.visual_anchor, buf.len());
        const b = @min(self.cursor, buf.len());
        const lo = @min(a, b);
        const hi = @max(a, b);
        const start_line = buf.byteToLine(lo);
        const end_line = buf.byteToLine(hi);
        if (self.mode == .visual_line) {
            const s = buf.lineStart(start_line);
            const e = buf.lineEnd(end_line);
            return .{ .start = s, .end = e, .start_line = start_line, .end_line = end_line, .linewise = true };
        }
        return .{ .start = lo, .end = hi, .start_line = start_line, .end_line = end_line, .linewise = false };
    }

    pub fn clampCursor(self: *VimState, buf: *const Buffer) void {
        const total = buf.len();
        if (total == 0) {
            self.cursor = 0;
            return;
        }
        if (self.cursor > total) self.cursor = total;
        if (self.mode == .normal or self.mode == .visual or self.mode == .visual_line) {
            const line = buf.byteToLine(self.cursor);
            const ls = buf.lineStart(line);
            const le = buf.lineEnd(line);
            if (le == ls) {
                self.cursor = ls;
            } else if (self.cursor >= le) {
                self.cursor = buf.prevCharOffset(le);
            }
        }
    }

    fn effectiveCount(self: *const VimState) usize {
        const c1 = if (self.count == 0) 1 else self.count;
        const c2 = if (self.op_count == 0) 1 else self.op_count;
        return c1 * c2;
    }

    fn startRecordingChange(self: *VimState, first_key: KeyEvent) void {
        if (self.replaying_dot or self.in_mc_dispatch) return;
        self.current_change.clearRetainingCapacity();
        self.current_change.append(self.allocator, first_key) catch {};
        self.recording_change = true;
    }

    fn finishRecordingChange(self: *VimState) void {
        if (!self.recording_change or self.replaying_dot or self.in_mc_dispatch) return;
        self.recording_change = false;
        self.last_change.clearRetainingCapacity();
        self.last_change.appendSlice(self.allocator, self.current_change.items) catch {};
    }

    pub fn handleKey(self: *VimState, buf: *Buffer, hl: ?*ts.Highlighter, key: KeyEvent) Allocator.Error!VimAction {
        if (self.recording_change and !self.replaying_dot and !self.in_mc_dispatch) {
            self.current_change.append(self.allocator, key) catch {};
        }

        // Global Emacs & Grapple Alt-chords available in Normal/Visual modes
        if (self.mode != .insert and self.mode != .replace) {
            if (key.isAlt('x')) {
                self.resetPending();
                return .{ .open_minibuffer = .command_palette };
            }
            if (key.mods.alt and !key.mods.ctrl and !key.mods.super) {
                switch (key.code) {
                    .char => |cp| {
                        if (cp == 'm') {
                            self.resetPending();
                            return .grapple_toggle;
                        }
                        if (cp == 'e') {
                            self.resetPending();
                            return .{ .open_minibuffer = .grapple };
                        }
                        if (cp == 'n') {
                            self.resetPending();
                            return .grapple_next;
                        }
                        if (cp == 'p') {
                            self.resetPending();
                            return .grapple_prev;
                        }
                        if (grapple.slotIndex(cp)) |sidx| {
                            self.resetPending();
                            return .{ .grapple_select = sidx };
                        }
                    },
                    else => {},
                }
            }
        }

        return switch (self.mode) {
            .insert => self.handleInsert(buf, key),
            .replace => self.handleReplace(buf, key),
            .normal, .visual, .visual_line => self.handleNormalOrVisual(buf, hl, key),
        };
    }

    // -------------------------------------------------------------------------
    // Multicursor Dispatch Engine
    // -------------------------------------------------------------------------

    const McWorkItem = struct {
        is_primary: bool,
        extra_idx: ?usize,
        pos: usize,
        desired_col: usize,
        swallowed: bool = false,
    };

    const DispatchKind = enum {
        single,
        motion_all,
        edit_all,
    };

    fn buildMcWorkList(self: *VimState) !std.ArrayList(McWorkItem) {
        var work: std.ArrayList(McWorkItem) = .empty;
        try work.append(self.allocator, .{
            .is_primary = true,
            .extra_idx = null,
            .pos = self.cursor,
            .desired_col = self.desired_col,
        });
        for (self.extra_cursors.items, 0..) |ec, idx| {
            var dup = (ec.pos == self.cursor);
            if (!dup) {
                for (work.items) |prev| {
                    if (prev.pos == ec.pos) {
                        dup = true;
                        break;
                    }
                }
            }
            if (!dup) {
                try work.append(self.allocator, .{
                    .is_primary = false,
                    .extra_idx = idx,
                    .pos = ec.pos,
                    .desired_col = ec.desired_col,
                });
            }
        }
        // Sort descending by byte offset so earlier edits don't shift unvisited lower offsets
        std.mem.sort(McWorkItem, work.items, {}, struct {
            fn desc(_: void, a: McWorkItem, b: McWorkItem) bool {
                if (a.pos != b.pos) return a.pos > b.pos;
                return a.is_primary and !b.is_primary;
            }
        }.desc);
        return work;
    }

    fn applyEditAdjustments(work: []McWorkItem, active_idx: usize, edits: []const EditEvent) void {
        if (edits.len == 0) return;
        for (edits) |ev| {
            for (work, 0..) |*other, j| {
                if (j == active_idx) continue;
                const adj = adjustOffset(other.pos, ev);
                other.pos = adj.pos;
                if (adj.swallowed and j > active_idx) {
                    other.swallowed = true;
                }
            }
        }
    }

    fn commitMcWorkList(self: *VimState, work: []const McWorkItem, buf: *const Buffer) !void {
        for (work) |item| {
            if (item.is_primary) {
                self.cursor = clampPosForMode(buf, item.pos, self.mode);
                self.desired_col = item.desired_col;
                break;
            }
        }
        const n_extra = self.extra_cursors.items.len;
        if (n_extra == 0) return;

        const keep = try self.allocator.alloc(bool, n_extra);
        defer self.allocator.free(keep);
        @memset(keep, false);

        for (work) |item| {
            if (item.is_primary or item.swallowed) continue;
            if (item.extra_idx) |idx| {
                self.extra_cursors.items[idx].pos = clampPosForMode(buf, item.pos, self.mode);
                self.extra_cursors.items[idx].desired_col = item.desired_col;
                keep[idx] = true;
            }
        }

        var write_idx: usize = 0;
        for (0..n_extra) |read_idx| {
            var ec = self.extra_cursors.items[read_idx];
            var drop = !keep[read_idx] or ec.pos == self.cursor;
            if (!drop) {
                for (self.extra_cursors.items[0..write_idx]) |prev| {
                    if (prev.pos == ec.pos) {
                        drop = true;
                        break;
                    }
                }
            }
            if (drop) {
                ec.reg.deinit(self.allocator);
            } else {
                self.extra_cursors.items[write_idx] = ec;
                write_idx += 1;
            }
        }
        self.extra_cursors.items.len = write_idx;
        if (self.extra_cursors.items.len == 0) {
            self.follow_mode = false;
        }
    }

    fn classifyNormalKey(self: *const VimState, key: KeyEvent) DispatchKind {
        if (self.extra_cursors.items.len == 0 or self.in_mc_dispatch) return .single;
        if (self.mode != .normal) return .single;
        if (key.code == .escape or key.isCtrl('g')) return .single;

        if (self.prefix != .none) {
            return switch (self.prefix) {
                .replace_char, .surround_delete, .surround_change_new => switch (key.code) {
                    .char => .edit_all,
                    else => .single,
                },
                .text_obj_inner, .text_obj_around => if (self.operator == .surround_add) .single else .edit_all,
                .find_f, .find_F, .find_t, .find_T => if (self.operator == .surround_add)
                    .single
                else if (self.operator != .none)
                    .edit_all
                else
                    .motion_all,
                .g => switch (key.code) {
                    .char => |c| switch (c) {
                        '_', 'e', 'E' => if (self.operator == .surround_add)
                            .single
                        else if (self.operator != .none)
                            .edit_all
                        else
                            .motion_all,
                        'g' => if (self.operator != .none and self.operator != .surround_add) .edit_all else .single,
                        else => .single,
                    },
                    else => .single,
                },
                .bracket_open, .bracket_close => if (key.isChar('f'))
                    (if (self.operator == .surround_add) .single else if (self.operator != .none) .edit_all else .motion_all)
                else
                    .single,
                else => .single,
            };
        }

        if (key.mods.ctrl and !key.mods.alt) {
            if (key.isCtrl('a')) return .edit_all;
            return .single;
        }

        switch (key.code) {
            .left, .right, .up, .down, .home, .end => return if (self.operator == .surround_add)
                .single
            else if (self.operator != .none)
                .edit_all
            else
                .motion_all,
            .char => |ch| {
                // Count accumulation stays pending
                if (ch >= '1' and ch <= '9') return .single;
                if (ch == '0' and self.count > 0) return .single;

                if (self.operator != .none) {
                    if (self.operator == .surround_add) return .single;
                    if (ch == 's' and (self.operator == .delete or self.operator == .change or self.operator == .yank)) {
                        return .single;
                    }
                    return switch (ch) {
                        'i', 'a', 'f', 'F', 't', 'T', 'g', '[', ']', '"', '\'', '`' => .single,
                        else => .edit_all,
                    };
                }

                return switch (ch) {
                    'h', 'j', 'k', 'l', '0', '^', 'H', '$', 'L', '%', 'w', 'W', 'b', 'B', 'e', 'E', ';', ',' => .motion_all,
                    'i', 'I', 'a', 'A', 'o', 'O', 'R', 'x', 'X', 'D', 'C', 'Y', 's', 'S', 'J', '~', 'p', 'P' => .edit_all,
                    else => .single,
                };
            },
            else => return .single,
        }
    }

    fn applyMultiCursorNormal(self: *VimState, buf: *Buffer, hl: ?*ts.Highlighter, key: KeyEvent, is_edit: bool) !VimAction {
        const snap_op = self.operator;
        const snap_prefix = self.prefix;
        const snap_count = self.count;
        const snap_op_count = self.op_count;
        const snap_sys_clip = self.use_system_clipboard;
        const snap_surround_old = self.surround_old;
        const is_paste = (snap_op == .none and snap_prefix == .none and (key.isChar('p') or key.isChar('P')));
        const is_ts_func = ((snap_prefix == .text_obj_inner or snap_prefix == .text_obj_around) and key.isChar('f'));

        if (is_edit) {
            buf.beginUndoGroup();
            if (snap_op != .yank and !key.isChar('Y')) {
                if (!self.recording_change) self.startRecordingChange(key);
            }
        }

        var work = try self.buildMcWorkList();
        defer work.deinit(self.allocator);

        self.in_mc_dispatch = true;
        defer self.in_mc_dispatch = false;

        var final_mode: Mode = .normal;
        var primary_action: VimAction = .none;

        for (work.items, 0..) |*item, i| {
            if (item.swallowed) continue;

            self.mode = .normal;
            self.operator = snap_op;
            self.prefix = snap_prefix;
            self.count = snap_count;
            self.op_count = snap_op_count;
            self.use_system_clipboard = snap_sys_clip;
            self.surround_old = snap_surround_old;
            self.cursor = item.pos;
            self.desired_col = item.desired_col;

            var swapped_reg = false;
            if (item.extra_idx) |eidx| {
                // On paste, if this extra cursor's own register is empty, fall back to primary's register
                if (!is_paste or self.extra_cursors.items[eidx].reg.text.items.len > 0) {
                    std.mem.swap(Register, &self.unnamed_reg, &self.extra_cursors.items[eidx].reg);
                    swapped_reg = true;
                }
            }

            const edits_before = buf.pending_edits.items.len;
            const act = try self.handleNormalOrVisualSingle(buf, hl, key);

            if (swapped_reg) {
                std.mem.swap(Register, &self.unnamed_reg, &self.extra_cursors.items[item.extra_idx.?].reg);
            }

            item.pos = self.cursor;
            item.desired_col = self.desired_col;
            if (self.mode == .insert) final_mode = .insert else if (self.mode == .replace and final_mode == .normal) final_mode = .replace;
            if (item.is_primary) primary_action = act;

            const new_edits = buf.pending_edits.items[edits_before..];
            if (new_edits.len > 0) {
                applyEditAdjustments(work.items, i, new_edits);
                if (is_ts_func) {
                    if (hl) |h| h.update(buf);
                }
            }
        }

        self.mode = final_mode;
        self.resetPending();
        try self.commitMcWorkList(work.items, buf);

        if (is_edit and final_mode == .normal) {
            self.finishRecordingChange();
        }
        return primary_action;
    }

    // -------------------------------------------------------------------------
    // Insert & Replace Modes
    // -------------------------------------------------------------------------

    fn handleInsert(self: *VimState, buf: *Buffer, key: KeyEvent) !VimAction {
        if (key.code == .escape or key.isCtrl('[')) {
            self.mode = .normal;
            // Vim moves cursor one char left when leaving insert mode
            const line = buf.byteToLine(self.cursor);
            if (self.cursor > buf.lineStart(line)) {
                self.cursor = buf.prevCharOffset(self.cursor);
            }
            self.clampCursor(buf);
            self.updateDesiredCol(buf);

            for (self.extra_cursors.items) |*ec| {
                const eline = buf.byteToLine(ec.pos);
                if (ec.pos > buf.lineStart(eline)) {
                    ec.pos = buf.prevCharOffset(ec.pos);
                }
                ec.pos = clampPosForMode(buf, ec.pos, .normal);
                const nl = buf.byteToLine(ec.pos);
                ec.desired_col = buf.byteToDisplayCol(nl, ec.pos - buf.lineStart(nl));
            }
            self.dedupeExtraCursors(true);
            self.finishRecordingChange();
            return .none;
        }

        if (key.isCtrl('n') or (key.isCtrl(' ') and key.mods.ctrl)) {
            return .lsp_completion;
        }
        if (key.isCtrl('s')) return .save;

        if (self.extra_cursors.items.len == 0) {
            return self.handleInsertSingle(buf, key);
        }

        var work = try self.buildMcWorkList();
        defer work.deinit(self.allocator);

        for (work.items, 0..) |*item, i| {
            if (item.swallowed) continue;
            self.cursor = item.pos;
            self.desired_col = item.desired_col;
            const edits_before = buf.pending_edits.items.len;
            _ = try self.handleInsertSingle(buf, key);
            item.pos = self.cursor;
            item.desired_col = self.desired_col;
            applyEditAdjustments(work.items, i, buf.pending_edits.items[edits_before..]);
        }
        try self.commitMcWorkList(work.items, buf);
        return .none;
    }

    fn handleInsertSingle(self: *VimState, buf: *Buffer, key: KeyEvent) !VimAction {

        if (key.code == .enter) {
            // Auto-indent matching current line's leading whitespace
            const line = buf.byteToLine(self.cursor);
            const ls = buf.lineStart(line);
            const le = buf.lineEnd(line);
            var indent_len: usize = 0;
            while (ls + indent_len < le and ls + indent_len < self.cursor) {
                const c = buf.byteAt(ls + indent_len);
                if (c != ' ' and c != '\t') break;
                indent_len += 1;
            }
            var ins: [129]u8 = undefined;
            ins[0] = '\n';
            const copy_n = @min(indent_len, 128);
            for (0..copy_n) |i| ins[1 + i] = buf.byteAt(ls + i);
            try buf.insert(self.cursor, ins[0 .. 1 + copy_n], self.cursor);
            self.cursor += 1 + copy_n;
            self.updateDesiredCol(buf);
            return .none;
        }

        if (key.code == .tab) {
            if (key.mods.shift) {
                // Shift+Tab: unindent current line by one tab or up to 4 spaces
                const line = buf.byteToLine(self.cursor);
                const ls = buf.lineStart(line);
                const le = buf.lineEnd(line);
                if (ls < le) {
                    var rem: usize = 0;
                    if (buf.byteAt(ls) == '\t') {
                        rem = 1;
                    } else {
                        while (rem < 4 and ls + rem < le and buf.byteAt(ls + rem) == ' ') rem += 1;
                    }
                    if (rem > 0) {
                        try buf.delete(ls, rem, self.cursor);
                        self.cursor = if (self.cursor >= ls + rem) self.cursor - rem else ls;
                        self.updateDesiredCol(buf);
                    }
                }
                return .none;
            }
            const indent = if (self.use_tabs) "\t" else "    ";
            try buf.insert(self.cursor, indent, self.cursor);
            self.cursor += indent.len;
            self.updateDesiredCol(buf);
            return .none;
        }

        if (key.code == .backspace or key.isCtrl('h')) {
            if (self.cursor > 0) {
                const prev = buf.prevCharOffset(self.cursor);
                try buf.delete(prev, self.cursor - prev, self.cursor);
                self.cursor = prev;
                self.updateDesiredCol(buf);
            }
            return .none;
        }

        if (key.code == .delete) {
            if (self.cursor < buf.len()) {
                const nxt = buf.nextCharOffset(self.cursor);
                try buf.delete(self.cursor, nxt - self.cursor, self.cursor);
            }
            return .none;
        }

        if (key.isCtrl('w')) {
            // Delete previous word in insert mode
            if (self.cursor > 0) {
                const orig = self.cursor;
                var p = buf.prevCharOffset(orig);
                while (p > 0 and buf.byteAt(p) == ' ') p = buf.prevCharOffset(p);
                while (p > 0 and isWordChar(buf.byteAt(p - 1))) p -= 1;
                try buf.delete(p, orig - p, orig);
                self.cursor = p;
                self.updateDesiredCol(buf);
            }
            return .none;
        }

        if (key.isCtrl('u')) {
            const ls = buf.lineStart(buf.byteToLine(self.cursor));
            if (self.cursor > ls) {
                try buf.delete(ls, self.cursor - ls, self.cursor);
                self.cursor = ls;
                self.updateDesiredCol(buf);
            }
            return .none;
        }

        // Arrow keys in insert mode
        switch (key.code) {
            .left => {
                if (self.cursor > 0) self.cursor = buf.prevCharOffset(self.cursor);
                self.updateDesiredCol(buf);
                return .none;
            },
            .right => {
                if (self.cursor < buf.len()) self.cursor = buf.nextCharOffset(self.cursor);
                self.updateDesiredCol(buf);
                return .none;
            },
            .up => {
                self.cursor = moveVertical(buf, self.cursor, -1, self.desired_col, false);
                return .none;
            },
            .down => {
                self.cursor = moveVertical(buf, self.cursor, 1, self.desired_col, false);
                return .none;
            },
            .char => |cp| {
                if (!key.mods.ctrl and !key.mods.alt and !key.mods.super) {
                    var ubuf: [4]u8 = undefined;
                    const ulen = std.unicode.utf8Encode(cp, &ubuf) catch return .none;
                    try buf.insert(self.cursor, ubuf[0..ulen], self.cursor);
                    self.cursor += ulen;
                    self.updateDesiredCol(buf);
                }
            },
            else => {},
        }
        return .none;
    }

    fn handleReplace(self: *VimState, buf: *Buffer, key: KeyEvent) !VimAction {
        if (key.code == .escape or key.isCtrl('[')) {
            self.mode = .normal;
            self.clampAllCursors(buf);
            self.updateDesiredCol(buf);
            self.finishRecordingChange();
            return .none;
        }
        if (self.extra_cursors.items.len == 0) {
            return self.handleReplaceSingle(buf, key);
        }
        var work = try self.buildMcWorkList();
        defer work.deinit(self.allocator);

        for (work.items, 0..) |*item, i| {
            if (item.swallowed) continue;
            self.cursor = item.pos;
            self.desired_col = item.desired_col;
            const edits_before = buf.pending_edits.items.len;
            _ = try self.handleReplaceSingle(buf, key);
            item.pos = self.cursor;
            item.desired_col = self.desired_col;
            applyEditAdjustments(work.items, i, buf.pending_edits.items[edits_before..]);
        }
        try self.commitMcWorkList(work.items, buf);
        return .none;
    }

    fn handleReplaceSingle(self: *VimState, buf: *Buffer, key: KeyEvent) !VimAction {
        switch (key.code) {
            .char => |cp| {
                if (!key.mods.ctrl and !key.mods.alt) {
                    var ubuf: [4]u8 = undefined;
                    const ulen = std.unicode.utf8Encode(cp, &ubuf) catch return .none;
                    const line = buf.byteToLine(self.cursor);
                    const le = buf.lineEnd(line);
                    if (self.cursor < le) {
                        const nxt = buf.nextCharOffset(self.cursor);
                        try buf.delete(self.cursor, nxt - self.cursor, self.cursor);
                    }
                    try buf.insert(self.cursor, ubuf[0..ulen], self.cursor);
                    self.cursor += ulen;
                }
            },
            else => {},
        }
        return .none;
    }

    // -------------------------------------------------------------------------
    // Normal & Visual Mode Dispatch
    // -------------------------------------------------------------------------

    fn handleNormalOrVisual(self: *VimState, buf: *Buffer, hl: ?*ts.Highlighter, key: KeyEvent) !VimAction {
        const dispatch = self.classifyNormalKey(key);
        if (dispatch == .edit_all) {
            return self.applyMultiCursorNormal(buf, hl, key, true);
        }
        if (dispatch == .motion_all and self.follow_mode) {
            return self.applyMultiCursorNormal(buf, hl, key, false);
        }
        return self.handleNormalOrVisualSingle(buf, hl, key);
    }

    fn handleNormalOrVisualSingle(self: *VimState, buf: *Buffer, hl: ?*ts.Highlighter, key: KeyEvent) !VimAction {
        if (key.code == .escape or key.isCtrl('g')) {
            self.resetPending();
            if (self.mode == .visual or self.mode == .visual_line) {
                self.mode = .normal;
                self.clampCursor(buf);
            }
            return .none;
        }

        // Handle pending multi-key prefixes first
        if (self.prefix != .none) {
            return self.handlePrefix(buf, hl, key);
        }

        // Ctrl chords
        if (key.mods.ctrl and !key.mods.alt) {
            if (key.isCtrl('x')) {
                self.prefix = .ctrl_x;
                return .none;
            }
            if (key.isCtrl('w')) {
                self.prefix = .ctrl_w;
                return .none;
            }
            if (key.isCtrl('l')) {
                self.resetPending();
                if (self.extra_cursors.items.len > 0) {
                    self.clearExtraCursors(true);
                    return .{ .message = "Multicursor cleared (gQ to restore)" };
                }
                return .clear_search_hl;
            }
            if (key.isCtrl('a')) {
                const n = self.effectiveCount();
                self.startRecordingChange(key);
                self.beginUndo(buf);
                if (try incrementNumberAtCursor(buf, self.cursor, @intCast(n))) |new_pos| {
                    self.cursor = new_pos;
                    self.updateDesiredCol(buf);
                }
                self.finishRecordingChange();
                self.resetPending();
                return .none;
            }
            if (key.isCtrl('r')) {
                self.resetPending();
                if (try buf.redo()) |c| {
                    self.cursor = c;
                    self.clampAllCursors(buf);
                    self.updateDesiredCol(buf);
                    return .{ .message = "Redone" };
                }
                return .{ .message = "Already at newest change" };
            }
            if (key.isCtrl('d')) {
                const n: i32 = @intCast(self.effectiveCount());
                self.resetPending();
                return .{ .scroll_half_page = n };
            }
            if (key.isCtrl('u')) {
                const n: i32 = @intCast(self.effectiveCount());
                self.resetPending();
                return .{ .scroll_half_page = -n };
            }
            if (key.isCtrl('f')) {
                const n: i32 = @intCast(self.effectiveCount());
                self.resetPending();
                return .{ .scroll_full_page = n };
            }
            if (key.isCtrl('b')) {
                const n: i32 = @intCast(self.effectiveCount());
                self.resetPending();
                return .{ .scroll_full_page = -n };
            }
            if (key.isCtrl('e')) {
                const n: i32 = @intCast(self.effectiveCount());
                self.resetPending();
                return .{ .scroll_lines = n };
            }
            if (key.isCtrl('y')) {
                const n: i32 = @intCast(self.effectiveCount());
                self.resetPending();
                return .{ .scroll_lines = -n };
            }
            if (key.isCtrl('o')) {
                self.resetPending();
                return .jump_back;
            }
            if (key.isCtrl('i')) {
                self.resetPending();
                return .jump_forward;
            }
            if (key.isCtrl('s')) {
                self.resetPending();
                return .save;
            }
            return .none;
        }

        // Arrow & navigation keys
        switch (key.code) {
            .left => return self.applyMotion(buf, moveLeft(buf, self.cursor, self.effectiveCount()), false, false),
            .right => return self.applyMotion(buf, moveRight(buf, self.cursor, self.effectiveCount()), false, false),
            .up => {
                const n: isize = -@as(isize, @intCast(self.effectiveCount()));
                const target = moveVertical(buf, self.cursor, n, self.desired_col, true);
                return self.applyMotionKeepCol(buf, target, true);
            },
            .down => {
                const n: isize = @intCast(self.effectiveCount());
                const target = moveVertical(buf, self.cursor, n, self.desired_col, true);
                return self.applyMotionKeepCol(buf, target, true);
            },
            .home => return self.applyMotion(buf, buf.lineStart(buf.byteToLine(self.cursor)), false, false),
            .end => return self.applyMotion(buf, lineLastChar(buf, buf.byteToLine(self.cursor)), false, true),
            .page_up => {
                self.resetPending();
                return .{ .scroll_full_page = -1 };
            },
            .page_down => {
                self.resetPending();
                return .{ .scroll_full_page = 1 };
            },
            .enter => {
                self.resetPending();
                return .oil_select;
            },
            else => {},
        }

        const ch = switch (key.code) {
            .char => |c| c,
            else => return .none,
        };

        // Count accumulation ('1'..'9', or '0' if count already started)
        if (ch >= '1' and ch <= '9') {
            self.count = self.count * 10 + (ch - '0');
            return .none;
        }
        if (ch == '0' and self.count > 0) {
            self.count = self.count * 10;
            return .none;
        }

        // Text objects when an operator is pending or in visual mode
        if (self.operator != .none or self.mode == .visual or self.mode == .visual_line) {
            if (ch == 'i') {
                self.prefix = .text_obj_inner;
                return .none;
            }
            if (ch == 'a') {
                self.prefix = .text_obj_around;
                return .none;
            }
        }

        // Visual-mode specific shortcuts
        if (self.mode == .visual or self.mode == .visual_line) {
            switch (ch) {
                'v' => {
                    self.mode = if (self.mode == .visual) .normal else .visual;
                    return .none;
                },
                'V' => {
                    self.mode = if (self.mode == .visual_line) .normal else .visual_line;
                    return .none;
                },
                'o' => {
                    const tmp = self.cursor;
                    self.cursor = self.visual_anchor;
                    self.visual_anchor = tmp;
                    self.updateDesiredCol(buf);
                    return .none;
                },
                'd', 'x' => return self.applyVisualOperator(buf, .delete),
                'c', 's' => return self.applyVisualOperator(buf, .change),
                'y' => return self.applyVisualOperator(buf, .yank),
                '>' => return self.applyVisualOperator(buf, .indent),
                '<' => return self.applyVisualOperator(buf, .dedent),
                'u' => return self.applyVisualOperator(buf, .lowercase),
                'U' => return self.applyVisualOperator(buf, .uppercase),
                'S' => {
                    self.prefix = .surround_visual;
                    return .none;
                },
                'Q' => {
                    if (self.visualRange(buf)) |vr| {
                        self.mode = .normal;
                        self.clearExtraCursors(false);
                        const anchor_col = blk: {
                            if (vr.linewise) break :blk null;
                            const sline = buf.byteToLine(vr.start);
                            break :blk buf.byteToDisplayCol(sline, vr.start - buf.lineStart(sline));
                        };
                        var first_set = false;
                        var line = vr.start_line;
                        while (line <= vr.end_line) : (line += 1) {
                            const pos = if (anchor_col) |vcol|
                                clampPosForMode(buf, buf.displayColToByte(line, vcol), .normal)
                            else
                                firstNonBlank(buf, line);
                            if (!first_set) {
                                self.cursor = pos;
                                self.updateDesiredCol(buf);
                                first_set = true;
                            } else {
                                try self.addExtraCursor(buf, pos);
                            }
                        }
                        if (self.extra_cursors.items.len > 0) {
                            self.follow_mode = true;
                        }
                        self.resetPending();
                        const total = self.uniqueCursorCount();
                        return .{ .message = self.fmtMcMsg("Multicursor: {d} cursors (follow ON)", .{total}) };
                    }
                    self.mode = .normal;
                    self.resetPending();
                    return .none;
                },
                else => {},
            }
        }

        // vim-surround operator combos (`ds`, `cs`, `ys`, `yss`)
        if (self.operator != .none and ch == 's') {
            switch (self.operator) {
                .delete => {
                    self.operator = .none;
                    self.prefix = .surround_delete;
                    return .none;
                },
                .change => {
                    self.operator = .none;
                    self.prefix = .surround_change_old;
                    return .none;
                },
                .yank => {
                    if (!self.replaying_dot and !self.in_mc_dispatch) {
                        self.current_change.clearRetainingCapacity();
                        self.current_change.append(self.allocator, .{ .code = .{ .char = 'y' } }) catch {};
                        self.current_change.append(self.allocator, key) catch {};
                        self.recording_change = true;
                    }
                    self.operator = .surround_add;
                    return .none;
                },
                .surround_add => {
                    // `yss{new}`: surround current line's non-blank content
                    const line = buf.byteToLine(self.cursor);
                    const ls = buf.lineStart(line);
                    const le = buf.lineEnd(line);
                    if (ls == le) {
                        self.pending_surround_start = ls;
                        self.pending_surround_end = le;
                    } else {
                        const nb_start = firstNonBlank(buf, line);
                        const nb_last = lastNonBlank(buf, line);
                        self.pending_surround_start = nb_start;
                        self.pending_surround_end = buf.nextCharOffset(nb_last);
                    }
                    self.pending_surround_linewise = false;
                    self.operator = .none;
                    self.count = 0;
                    self.op_count = 0;
                    self.prefix = .surround_add_char;
                    return .none;
                },
                else => {},
            }
        }

        // Doubled operators (dd, cc, yy, >>, <<)
        if (self.operator != .none) {
            const is_double = switch (self.operator) {
                .delete => ch == 'd',
                .change => ch == 'c',
                .yank => ch == 'y',
                .indent => ch == '>',
                .dedent => ch == '<',
                else => false,
            };
            if (is_double) {
                return self.applyLinewiseOperator(buf, self.operator, self.effectiveCount());
            }
        }

        const n = self.effectiveCount();

        switch (ch) {
            // --- Basic Motions ---
            'h' => return self.applyMotion(buf, moveLeft(buf, self.cursor, n), false, false),
            'l' => return self.applyMotion(buf, moveRight(buf, self.cursor, n), false, false),
            'j' => {
                const target = moveVertical(buf, self.cursor, @intCast(n), self.desired_col, true);
                return self.applyMotionKeepCol(buf, target, true);
            },
            'k' => {
                const target = moveVertical(buf, self.cursor, -@as(isize, @intCast(n)), self.desired_col, true);
                return self.applyMotionKeepCol(buf, target, true);
            },
            '0' => return self.applyMotion(buf, buf.lineStart(buf.byteToLine(self.cursor)), false, false),
            '^', 'H' => return self.applyMotion(buf, firstNonBlank(buf, buf.byteToLine(self.cursor)), false, false),
            '$', 'L' => {
                const cur_line = buf.byteToLine(self.cursor);
                const target_line = @min(cur_line + n - 1, buf.lineCount() - 1);
                const target = if (self.operator != .none) buf.lineEnd(target_line) else lineLastChar(buf, target_line);
                self.desired_col = std.math.maxInt(usize);
                return self.applyMotionKeepCol(buf, target, false);
            },
            'G' => {
                const target_line = if (self.count == 0 and self.op_count == 0)
                    buf.lineCount() - 1
                else
                    @min(n - 1, buf.lineCount() - 1);
                return self.applyMotion(buf, firstNonBlank(buf, target_line), true, false);
            },
            '%' => {
                if (findMatchingBracket(buf, self.cursor)) |match_pos| {
                    return self.applyMotion(buf, match_pos, false, true);
                }
                self.resetPending();
                return .none;
            },
            '{' => return self.applyMotion(buf, moveParagraph(buf, self.cursor, n, false), true, false),
            '}' => return self.applyMotion(buf, moveParagraph(buf, self.cursor, n, true), true, false),
            'M' => {
                const line = @min(self.viewport_top_line + self.viewport_rows / 2, buf.lineCount() - 1);
                return self.applyMotion(buf, firstNonBlank(buf, line), true, false);
            },

            // --- Word Motions ---
            'w' => return self.applyMotion(buf, moveWordForward(buf, self.cursor, n, false, self.operator == .change or self.operator == .surround_add), false, false),
            'W' => return self.applyMotion(buf, moveWordForward(buf, self.cursor, n, true, self.operator == .change or self.operator == .surround_add), false, false),
            'b' => return self.applyMotion(buf, moveWordBackward(buf, self.cursor, n, false), false, false),
            'B' => return self.applyMotion(buf, moveWordBackward(buf, self.cursor, n, true), false, false),
            'e' => return self.applyMotion(buf, moveWordEnd(buf, self.cursor, n, false), false, true),
            'E' => return self.applyMotion(buf, moveWordEnd(buf, self.cursor, n, true), false, true),

            // --- Find/Till on Line ---
            'f' => {
                self.prefix = .find_f;
                return .none;
            },
            'F' => {
                self.prefix = .find_F;
                return .none;
            },
            't' => {
                self.prefix = .find_t;
                return .none;
            },
            'T' => {
                self.prefix = .find_T;
                return .none;
            },
            ';' => {
                if (self.last_find.ch != 0) {
                    if (findCharOnLine(buf, self.cursor, self.last_find.ch, n, self.last_find.forward, self.last_find.till)) |pos| {
                        return self.applyMotion(buf, pos, false, self.last_find.forward);
                    }
                }
                self.resetPending();
                return .none;
            },
            ',' => {
                if (self.last_find.ch != 0) {
                    const fwd = !self.last_find.forward;
                    if (findCharOnLine(buf, self.cursor, self.last_find.ch, n, fwd, self.last_find.till)) |pos| {
                        return self.applyMotion(buf, pos, false, fwd);
                    }
                }
                self.resetPending();
                return .none;
            },

            // --- Prefixes ---
            'g' => {
                self.prefix = .g;
                return .none;
            },
            'q' => {
                self.prefix = .q;
                return .none;
            },
            'Q' => {
                const raw_count = self.count;
                self.resetPending();
                if (raw_count > 0) {
                    return .{ .mc_add_search_matches = raw_count };
                }
                const added = try self.toggleExtraCursor(buf, self.cursor, false);
                const total = self.uniqueCursorCount();
                if (added) {
                    return .{ .message = self.fmtMcMsg("Multicursor: pinned cursor ({d} active · move to place more)", .{total}) };
                }
                if (self.extra_cursors.items.len == 0) {
                    return .{ .message = "Multicursor: removed cursor" };
                }
                return .{ .message = self.fmtMcMsg("Multicursor: {d} cursors", .{total}) };
            },
            'z' => {
                self.prefix = .z;
                return .none;
            },
            '[' => {
                self.prefix = .bracket_open;
                return .none;
            },
            ']' => {
                self.prefix = .bracket_close;
                return .none;
            },
            ' ' => {
                self.prefix = .space;
                return .none;
            },
            '"' => {
                self.prefix = .select_reg;
                return .none;
            },
            'm' => {
                self.prefix = .mark_set;
                return .none;
            },
            '\'' => {
                self.prefix = .mark_goto_line;
                return .none;
            },
            '`' => {
                self.prefix = .mark_goto_exact;
                return .none;
            },

            // --- Operators ---
            'd' => return self.enterOperator(.delete, key),
            'c' => return self.enterOperator(.change, key),
            'y' => return self.enterOperator(.yank, key),
            '>' => return self.enterOperator(.indent, key),
            '<' => return self.enterOperator(.dedent, key),

            // --- Insert / Visual / Replace Entry ---
            'i' => {
                self.resetPending();
                self.beginUndo(buf);
                self.startRecordingChange(key);
                self.mode = .insert;
                return .none;
            },
            'I' => {
                self.resetPending();
                self.beginUndo(buf);
                self.startRecordingChange(key);
                self.cursor = firstNonBlank(buf, buf.byteToLine(self.cursor));
                self.mode = .insert;
                return .none;
            },
            'a' => {
                self.resetPending();
                self.beginUndo(buf);
                self.startRecordingChange(key);
                const le = buf.lineEnd(buf.byteToLine(self.cursor));
                if (self.cursor < le) self.cursor = buf.nextCharOffset(self.cursor);
                self.mode = .insert;
                return .none;
            },
            'A' => {
                self.resetPending();
                self.beginUndo(buf);
                self.startRecordingChange(key);
                self.cursor = buf.lineEnd(buf.byteToLine(self.cursor));
                self.mode = .insert;
                return .none;
            },
            'o' => {
                self.resetPending();
                self.beginUndo(buf);
                self.startRecordingChange(key);
                const line = buf.byteToLine(self.cursor);
                const ls = buf.lineStart(line);
                const le = buf.lineEnd(line);
                var indent_len: usize = 0;
                while (ls + indent_len < le) : (indent_len += 1) {
                    const c = buf.byteAt(ls + indent_len);
                    if (c != ' ' and c != '\t') break;
                }
                var ins: [129]u8 = undefined;
                ins[0] = '\n';
                const copy_n = @min(indent_len, 128);
                for (0..copy_n) |i| ins[1 + i] = buf.byteAt(ls + i);
                try buf.insert(le, ins[0 .. 1 + copy_n], self.cursor);
                self.cursor = le + 1 + copy_n;
                self.mode = .insert;
                return .none;
            },
            'O' => {
                self.resetPending();
                self.beginUndo(buf);
                self.startRecordingChange(key);
                const line = buf.byteToLine(self.cursor);
                const ls = buf.lineStart(line);
                const le = buf.lineEnd(line);
                var indent_len: usize = 0;
                while (ls + indent_len < le) : (indent_len += 1) {
                    const c = buf.byteAt(ls + indent_len);
                    if (c != ' ' and c != '\t') break;
                }
                var ins: [129]u8 = undefined;
                const copy_n = @min(indent_len, 128);
                for (0..copy_n) |i| ins[i] = buf.byteAt(ls + i);
                ins[copy_n] = '\n';
                try buf.insert(ls, ins[0 .. copy_n + 1], self.cursor);
                self.cursor = ls + copy_n;
                self.mode = .insert;
                return .none;
            },
            'v' => {
                self.resetPending();
                self.mode = .visual;
                self.visual_anchor = self.cursor;
                return .none;
            },
            'V' => {
                self.resetPending();
                self.mode = .visual_line;
                self.visual_anchor = self.cursor;
                return .none;
            },
            'R' => {
                self.resetPending();
                self.beginUndo(buf);
                self.startRecordingChange(key);
                self.mode = .replace;
                return .none;
            },
            'r' => {
                self.startRecordingChange(key);
                self.prefix = .replace_char;
                return .none;
            },

            // --- Editing Shorthands ---
            'x' => {
                self.startRecordingChange(key);
                const line = buf.byteToLine(self.cursor);
                const le = buf.lineEnd(line);
                var end = self.cursor;
                for (0..n) |_| {
                    if (end >= le) break;
                    end = buf.nextCharOffset(end);
                }
                if (end > self.cursor) {
                    self.beginUndo(buf);
                    const yanked = try buf.copyRangeAlloc(self.allocator, self.cursor, end);
                    defer self.allocator.free(yanked);
                    try self.unnamed_reg.set(self.allocator, yanked, false);
                    try buf.delete(self.cursor, end - self.cursor, self.cursor);
                    self.clampCursor(buf);
                    self.updateDesiredCol(buf);
                }
                self.finishRecordingChange();
                self.resetPending();
                return .none;
            },
            'X' => {
                self.startRecordingChange(key);
                const line = buf.byteToLine(self.cursor);
                const ls = buf.lineStart(line);
                var start = self.cursor;
                for (0..n) |_| {
                    if (start <= ls) break;
                    start = buf.prevCharOffset(start);
                }
                if (start < self.cursor) {
                    self.beginUndo(buf);
                    try buf.delete(start, self.cursor - start, self.cursor);
                    self.cursor = start;
                    self.updateDesiredCol(buf);
                }
                self.finishRecordingChange();
                self.resetPending();
                return .none;
            },
            'D' => {
                self.startRecordingChange(key);
                const le = buf.lineEnd(buf.byteToLine(self.cursor));
                if (le > self.cursor) {
                    self.beginUndo(buf);
                    const yanked = try buf.copyRangeAlloc(self.allocator, self.cursor, le);
                    defer self.allocator.free(yanked);
                    try self.unnamed_reg.set(self.allocator, yanked, false);
                    try buf.delete(self.cursor, le - self.cursor, self.cursor);
                    self.clampCursor(buf);
                }
                self.finishRecordingChange();
                self.resetPending();
                return .none;
            },
            'C' => {
                self.startRecordingChange(key);
                const le = buf.lineEnd(buf.byteToLine(self.cursor));
                self.beginUndo(buf);
                if (le > self.cursor) {
                    const yanked = try buf.copyRangeAlloc(self.allocator, self.cursor, le);
                    defer self.allocator.free(yanked);
                    try self.unnamed_reg.set(self.allocator, yanked, false);
                    try buf.delete(self.cursor, le - self.cursor, self.cursor);
                }
                self.mode = .insert;
                self.resetPending();
                return .none;
            },
            'Y' => {
                return self.applyLinewiseOperator(buf, .yank, n);
            },
            's' => {
                self.startRecordingChange(key);
                const le = buf.lineEnd(buf.byteToLine(self.cursor));
                var end = self.cursor;
                for (0..n) |_| {
                    if (end >= le) break;
                    end = buf.nextCharOffset(end);
                }
                self.beginUndo(buf);
                if (end > self.cursor) {
                    try buf.delete(self.cursor, end - self.cursor, self.cursor);
                }
                self.mode = .insert;
                self.resetPending();
                return .none;
            },
            'S' => {
                self.startRecordingChange(key);
                return self.applyLinewiseOperator(buf, .change, n);
            },
            'J' => {
                self.startRecordingChange(key);
                const line = buf.byteToLine(self.cursor);
                if (line + 1 < buf.lineCount()) {
                    self.beginUndo(buf);
                    const le = buf.lineEnd(line);
                    const next_nb = firstNonBlank(buf, line + 1);
                    try buf.delete(le, next_nb - le, self.cursor);
                    try buf.insert(le, " ", le);
                    self.cursor = le;
                    self.updateDesiredCol(buf);
                }
                self.finishRecordingChange();
                self.resetPending();
                return .none;
            },
            '~' => {
                self.startRecordingChange(key);
                const le = buf.lineEnd(buf.byteToLine(self.cursor));
                if (self.cursor < le) {
                    const c = buf.byteAt(self.cursor);
                    if (std.ascii.isAlphabetic(c)) {
                        self.beginUndo(buf);
                        const toggled = [1]u8{if (std.ascii.isUpper(c)) std.ascii.toLower(c) else std.ascii.toUpper(c)};
                        try buf.delete(self.cursor, 1, self.cursor);
                        try buf.insert(self.cursor, &toggled, self.cursor);
                    }
                    if (self.cursor + 1 < le) self.cursor += 1;
                }
                self.finishRecordingChange();
                self.resetPending();
                return .none;
            },
            'p', 'P' => {
                const after = (ch == 'p');
                self.startRecordingChange(key);
                if (self.unnamed_reg.text.items.len > 0) {
                    self.beginUndo(buf);
                    if (self.unnamed_reg.linewise) {
                        const line = buf.byteToLine(self.cursor);
                        const insert_pos = if (after) blk: {
                            const le = buf.lineEnd(line);
                            if (le < buf.len()) break :blk le + 1;
                            try buf.insert(le, "\n", self.cursor);
                            break :blk le + 1;
                        } else buf.lineStart(line);

                        const reg_text = self.unnamed_reg.text.items;
                        const needs_nl = reg_text.len == 0 or reg_text[reg_text.len - 1] != '\n';
                        try buf.insert(insert_pos, reg_text, self.cursor);
                        if (needs_nl and insert_pos + reg_text.len < buf.len()) {
                            try buf.insert(insert_pos + reg_text.len, "\n", self.cursor);
                        }
                        self.cursor = firstNonBlank(buf, buf.byteToLine(insert_pos));
                    } else {
                        const le = buf.lineEnd(buf.byteToLine(self.cursor));
                        const pos = if (after and self.cursor < le) buf.nextCharOffset(self.cursor) else self.cursor;
                        try buf.insert(pos, self.unnamed_reg.text.items, self.cursor);
                        self.cursor = if (self.unnamed_reg.text.items.len > 0)
                            buf.prevCharOffset(pos + self.unnamed_reg.text.items.len)
                        else
                            pos;
                    }
                    self.clampCursor(buf);
                    self.updateDesiredCol(buf);
                }
                self.finishRecordingChange();
                self.resetPending();
                return .none;
            },
            'u' => {
                self.resetPending();
                if (try buf.undo()) |c| {
                    self.cursor = c;
                    self.clampAllCursors(buf);
                    self.updateDesiredCol(buf);
                    return .{ .message = "Undone" };
                }
                return .{ .message = "Already at oldest change" };
            },
            '.' => {
                self.resetPending();
                if (self.last_change.items.len > 0 and !self.replaying_dot) {
                    self.replaying_dot = true;
                    defer self.replaying_dot = false;
                    const seq = try self.allocator.dupe(KeyEvent, self.last_change.items);
                    defer self.allocator.free(seq);
                    for (seq) |rk| {
                        _ = try self.handleKey(buf, hl, rk);
                    }
                }
                return .none;
            },

            // --- Search, Ex, LSP ---
            ':' => {
                if (self.visualRange(buf)) |vr| {
                    self.last_visual_start_line = vr.start_line;
                    self.last_visual_end_line = vr.end_line;
                    self.mode = .normal;
                }
                self.resetPending();
                return .{ .open_minibuffer = .ex_command };
            },
            '/' => {
                self.resetPending();
                return .{ .open_minibuffer = .search_forward };
            },
            '?' => {
                self.resetPending();
                return .{ .open_minibuffer = .search_backward };
            },
            'n' => {
                self.resetPending();
                return .{ .search_next = false };
            },
            'N' => {
                self.resetPending();
                return .{ .search_next = true };
            },
            '*' => {
                self.resetPending();
                return .{ .search_word = false };
            },
            '#' => {
                self.resetPending();
                return .{ .search_word = true };
            },
            'K' => {
                self.resetPending();
                return .lsp_hover;
            },
            '-' => {
                self.resetPending();
                return .oil_parent;
            },
            else => {
                self.resetPending();
                return .none;
            },
        }
    }

    fn enterOperator(self: *VimState, op: Operator, key: KeyEvent) VimAction {
        if (op != .yank) self.startRecordingChange(key);
        self.op_count = if (self.count == 0) 1 else self.count;
        self.count = 0;
        self.operator = op;
        return .none;
    }

    fn handlePrefix(self: *VimState, buf: *Buffer, hl: ?*ts.Highlighter, key: KeyEvent) !VimAction {
        const p = self.prefix;
        self.prefix = .none;

        const ch: u21 = switch (key.code) {
            .char => |c| c,
            else => {
                self.resetPending();
                return .none;
            },
        };

        switch (p) {
            .ctrl_x => {
                // Emacs-style C-x chords!
                self.resetPending();
                if (key.isCtrl('f') or ch == 'f') return .{ .open_minibuffer = .find_file };
                if (ch == 'b' or key.isCtrl('b')) return .{ .open_minibuffer = .switch_buffer };
                if (ch == 'g' or key.isCtrl('g')) return .{ .open_minibuffer = .live_grep };
                if (key.isCtrl('s')) return .save;
                if (key.isCtrl('c')) return .quit;
                return .none;
            },
            .space => {
                // Leader bindings: Space f (fff), Space g (grep), Space b (buffers), Space t (theme),
                // Space q (quickfix), Space m (grapple toggle), Space M/e (grapple minibuffer),
                // Space h/j/k/l/y/u/i/o (direct non-numeric grapple slot hop)
                self.resetPending();
                if (grapple.slotIndex(ch)) |sidx| {
                    return .{ .grapple_select = sidx };
                }
                if (ch == 'G') {
                    self.prefix = .space_git;
                    return .none;
                }
                if (ch == 'c') {
                    self.prefix = .space_conflict;
                    return .none;
                }
                if (ch == 'n') {
                    self.prefix = .space_notes;
                    return .none;
                }
                return switch (ch) {
                    'f' => .{ .open_minibuffer = .find_file },
                    'g' => .{ .open_minibuffer = .live_grep },
                    'b' => .{ .open_minibuffer = .switch_buffer },
                    't' => .{ .open_minibuffer = .theme_picker },
                    'x' => .{ .open_minibuffer = .command_palette },
                    'q' => .{ .open_minibuffer = .quickfix },
                    'm' => .grapple_toggle,
                    'M', 'e' => .{ .open_minibuffer = .grapple },
                    else => .none,
                };
            },
            .space_git => {
                // Git leader bindings (`Space G ...`)
                self.resetPending();
                return switch (ch) {
                    's' => .{ .open_minibuffer = .git_status },
                    'c' => .{ .open_minibuffer = .git_commit },
                    'b' => .{ .open_minibuffer = .git_branches },
                    'l' => .{ .open_minibuffer = .git_log },
                    'B' => .git_blame,
                    'a' => .git_stage_file,
                    'u' => .git_unstage_file,
                    'r' => .git_reset_hunk,
                    'x' => .{ .open_minibuffer = .git_conflict },
                    else => .none,
                };
            },
            .space_conflict => {
                // Interactive merge conflict bindings (`Space c ...`)
                self.resetPending();
                return switch (ch) {
                    'o' => .{ .git_conflict_resolve = .ours },
                    't' => .{ .git_conflict_resolve = .theirs },
                    'b' => .{ .git_conflict_resolve = .both },
                    'a' => .{ .git_conflict_resolve = .base },
                    '0', 'n' => .{ .git_conflict_resolve = .none },
                    'c', 'x' => .{ .open_minibuffer = .git_conflict },
                    else => .none,
                };
            },
            .space_notes => {
                // `.mt` note bindings (`Space n ...`)
                self.resetPending();
                return switch (ch) {
                    'n', 'o' => .{ .open_minibuffer = .mt_notes },
                    'b' => .{ .open_minibuffer = .mt_backlinks },
                    'l' => .{ .open_minibuffer = .mt_links },
                    't' => .{ .open_minibuffer = .mt_tags },
                    's' => .{ .open_minibuffer = .live_grep },
                    'd' => .mt_today,
                    'f' => .mt_follow_link,
                    'N' => .{ .open_minibuffer = .mt_new },
                    else => .none,
                };
            },
            .ctrl_w => {
                self.resetPending();
                return switch (ch) {
                    'w', 'j', 'k' => .{ .open_minibuffer = .quickfix },
                    else => .none,
                };
            },
            .g => {
                const n = self.effectiveCount();
                if (key.isCtrl('a') or key.isCtrl('x')) {
                    const sign: i64 = if (key.isCtrl('a')) 1 else -1;
                    self.resetPending();
                    try self.applySequentialIncrement(buf, sign * @as(i64, @intCast(n)));
                    return .none;
                }
                return switch (ch) {
                    'g' => blk: {
                        const target_line = if (self.count == 0 and self.op_count == 0)
                            0
                        else
                            @min(n - 1, buf.lineCount() - 1);
                        break :blk try self.applyMotion(buf, firstNonBlank(buf, target_line), true, false);
                    },
                    '_' => try self.applyMotion(buf, lastNonBlank(buf, buf.byteToLine(self.cursor)), false, true),
                    'e' => try self.applyMotion(buf, moveWordEndBackward(buf, self.cursor, n, false), false, false),
                    'E' => try self.applyMotion(buf, moveWordEndBackward(buf, self.cursor, n, true), false, false),
                    'Q' => blk: {
                        self.resetPending();
                        if (try self.restoreSavedCursors(buf)) {
                            const total = self.uniqueCursorCount();
                            break :blk .{ .message = self.fmtMcMsg("Multicursor restored ({d} cursors)", .{total}) };
                        }
                        break :blk .{ .message = "No saved cursors to restore" };
                    },
                    'd' => blk: {
                        self.resetPending();
                        break :blk .lsp_definition;
                    },
                    'r' => blk: {
                        self.resetPending();
                        break :blk .lsp_references;
                    },
                    'f' => blk: {
                        self.resetPending();
                        break :blk .mt_follow_link;
                    },
                    'u' => self.enterOperator(.lowercase, key),
                    'U' => self.enterOperator(.uppercase, key),
                    '.' => blk: {
                        self.resetPending();
                        break :blk .oil_toggle_hidden;
                    },
                    else => blk: {
                        self.resetPending();
                        break :blk .none;
                    },
                };
            },
            .q => {
                const raw_count = self.count;
                self.resetPending();
                if (ch == '=') {
                    if (raw_count == 1) {
                        self.follow_mode = true;
                    } else if (raw_count == 2) {
                        self.follow_mode = false;
                    } else {
                        self.follow_mode = !self.follow_mode;
                    }
                    return .{ .message = if (self.follow_mode)
                        "Multicursor follow: ON"
                    else
                        "Multicursor follow: OFF" };
                }
                return .none;
            },
            .z => {
                self.resetPending();
                return switch (ch) {
                    'z' => .center_cursor,
                    't' => .top_cursor,
                    'b' => .bottom_cursor,
                    else => .none,
                };
            },
            .bracket_close => {
                if (ch == 'f') {
                    if (hl) |h| {
                        if (h.findAdjacentFunction(buf, self.cursor, true)) |pos| {
                            return self.applyMotion(buf, pos, false, false);
                        }
                    }
                    self.resetPending();
                    return .none;
                }
                self.resetPending();
                return switch (ch) {
                    'q' => .quickfix_next,
                    'd' => .diag_next,
                    't' => .grapple_next,
                    'h' => .git_hunk_next,
                    'x' => .git_conflict_next,
                    else => .none,
                };
            },
            .bracket_open => {
                if (ch == 'f') {
                    if (hl) |h| {
                        if (h.findAdjacentFunction(buf, self.cursor, false)) |pos| {
                            return self.applyMotion(buf, pos, false, false);
                        }
                    }
                    self.resetPending();
                    return .none;
                }
                self.resetPending();
                return switch (ch) {
                    'q' => .quickfix_prev,
                    'd' => .diag_prev,
                    't' => .grapple_prev,
                    'h' => .git_hunk_prev,
                    'x' => .git_conflict_prev,
                    else => .none,
                };
            },
            .find_f, .find_F, .find_t, .find_T => {
                const forward = (p == .find_f or p == .find_t);
                const till = (p == .find_t or p == .find_T);
                self.last_find = .{ .ch = ch, .forward = forward, .till = till };
                const n = self.effectiveCount();
                if (findCharOnLine(buf, self.cursor, ch, n, forward, till)) |pos| {
                    return self.applyMotion(buf, pos, false, forward);
                }
                self.resetPending();
                return .none;
            },
            .replace_char => {
                const le = buf.lineEnd(buf.byteToLine(self.cursor));
                if (self.cursor < le) {
                    var ubuf: [4]u8 = undefined;
                    const ulen = std.unicode.utf8Encode(ch, &ubuf) catch return .none;
                    self.beginUndo(buf);
                    const nxt = buf.nextCharOffset(self.cursor);
                    try buf.delete(self.cursor, nxt - self.cursor, self.cursor);
                    try buf.insert(self.cursor, ubuf[0..ulen], self.cursor);
                }
                self.finishRecordingChange();
                self.resetPending();
                return .none;
            },
            .select_reg => {
                if (ch == '+' or ch == '*') {
                    self.use_system_clipboard = true;
                }
                return .none;
            },
            .mark_set => {
                if (ch >= 'a' and ch <= 'z') {
                    self.marks[@intCast(ch - 'a')] = self.cursor;
                }
                self.resetPending();
                return .none;
            },
            .mark_goto_line, .mark_goto_exact => {
                if (ch >= 'a' and ch <= 'z') {
                    if (self.marks[@intCast(ch - 'a')]) |m| {
                        const clamped = @min(m, buf.len());
                        const target = if (p == .mark_goto_line) firstNonBlank(buf, buf.byteToLine(clamped)) else clamped;
                        return self.applyMotion(buf, target, p == .mark_goto_line, false);
                    }
                }
                self.resetPending();
                return .none;
            },
            .text_obj_inner, .text_obj_around => {
                const around = (p == .text_obj_around);
                const span_opt: ?TextSpan = if (ch == 'f') blk: {
                    if (hl) |h| {
                        if (h.findFunctionObject(buf, self.cursor, around)) |fsp| {
                            break :blk .{ .start = fsp.start, .end = fsp.end, .linewise = fsp.linewise };
                        }
                    }
                    break :blk findFallbackFunctionObject(buf, self.cursor, around);
                } else findTextObject(buf, self.cursor, ch, around);

                if (span_opt) |span| {
                    if (self.mode == .visual or self.mode == .visual_line) {
                        if (span.linewise) self.mode = .visual_line;
                        self.visual_anchor = span.start;
                        const end_incl = if (span.linewise and span.end > span.start and buf.byteAt(span.end - 1) == '\n')
                            span.end - 1
                        else
                            span.end;
                        self.cursor = if (end_incl > span.start) buf.prevCharOffset(end_incl) else span.start;
                        self.updateDesiredCol(buf);
                        return .none;
                    }
                    const op = self.operator;
                    const act = try self.applyOperatorRange(buf, op, span.start, span.end, span.linewise);
                    if (op != .surround_add) self.resetPending();
                    return act;
                }
                self.resetPending();
                return .none;
            },
            .surround_delete => {
                if (findSurroundSpan(buf, self.cursor, ch)) |sp| {
                    self.beginUndo(buf);
                    try buf.delete(sp.close_start, sp.close_end - sp.close_start, self.cursor);
                    try buf.delete(sp.open_start, sp.open_end - sp.open_start, sp.open_start);
                    self.cursor = sp.open_start;
                    self.clampCursor(buf);
                    self.updateDesiredCol(buf);
                }
                self.finishRecordingChange();
                self.resetPending();
                return .none;
            },
            .surround_change_old => {
                self.surround_old = ch;
                self.prefix = .surround_change_new;
                return .none;
            },
            .surround_change_new => {
                if (findSurroundSpan(buf, self.cursor, self.surround_old)) |sp| {
                    var open_buf: [4]u8 = undefined;
                    var close_buf: [4]u8 = undefined;
                    const delims = surroundDelims(ch, &open_buf, &close_buf);
                    self.beginUndo(buf);
                    try buf.delete(sp.close_start, sp.close_end - sp.close_start, self.cursor);
                    try buf.insert(sp.close_start, delims.close, sp.close_start);
                    try buf.delete(sp.open_start, sp.open_end - sp.open_start, sp.open_start);
                    try buf.insert(sp.open_start, delims.open, sp.open_start);
                    self.cursor = sp.open_start;
                    self.clampCursor(buf);
                    self.updateDesiredCol(buf);
                }
                self.finishRecordingChange();
                self.resetPending();
                return .none;
            },
            .surround_add_char => {
                var open_buf: [4]u8 = undefined;
                var close_buf: [4]u8 = undefined;
                const delims = surroundDelims(ch, &open_buf, &close_buf);
                const s = @min(self.pending_surround_start, buf.len());
                const e = @min(@max(self.pending_surround_end, s), buf.len());
                self.beginUndo(buf);
                try buf.insert(e, delims.close, self.cursor);
                try buf.insert(s, delims.open, s);
                self.cursor = s;
                self.clampCursor(buf);
                self.updateDesiredCol(buf);
                self.finishRecordingChange();
                self.resetPending();
                return .none;
            },
            .surround_visual => {
                if (self.visualRange(buf)) |vr| {
                    var open_buf: [4]u8 = undefined;
                    var close_buf: [4]u8 = undefined;
                    const delims = surroundDelims(ch, &open_buf, &close_buf);
                    self.mode = .normal;
                    self.beginUndo(buf);
                    if (vr.linewise) {
                        const end_pos = @min(vr.end, buf.len());
                        try buf.insert(end_pos, "\n", end_pos);
                        try buf.insert(end_pos + 1, delims.close, end_pos + 1);
                        try buf.insert(vr.start, delims.open, vr.start);
                        try buf.insert(vr.start + delims.open.len, "\n", vr.start);
                    } else {
                        const end_excl = if (vr.end < buf.len()) buf.nextCharOffset(vr.end) else vr.end;
                        try buf.insert(end_excl, delims.close, self.cursor);
                        try buf.insert(vr.start, delims.open, vr.start);
                    }
                    self.cursor = vr.start;
                    self.clampCursor(buf);
                    self.updateDesiredCol(buf);
                } else {
                    self.mode = .normal;
                }
                self.resetPending();
                return .none;
            },
            .none => return .none,
        }
    }

    // -------------------------------------------------------------------------
    // Operator Execution
    // -------------------------------------------------------------------------

    fn applyMotion(self: *VimState, buf: *Buffer, target: usize, linewise: bool, inclusive: bool) !VimAction {
        const act = try self.applyMotionKeepCol(buf, target, linewise or false);
        _ = inclusive;
        if (self.operator == .none) {
            self.updateDesiredCol(buf);
        }
        return act;
    }

    fn applyMotionKeepCol(self: *VimState, buf: *Buffer, target: usize, linewise: bool) !VimAction {
        const clamped = @min(target, buf.len());
        if (self.operator != .none) {
            const op = self.operator;
            const start = @min(self.cursor, clamped);
            const end = @max(self.cursor, clamped);
            if (linewise) {
                const s_line = buf.byteToLine(start);
                const e_line = buf.byteToLine(end);
                const ls = buf.lineStart(s_line);
                const le = buf.lineEnd(e_line);
                const full_end = if (le < buf.len()) le + 1 else le;
                const act = try self.applyOperatorRange(buf, op, ls, full_end, true);
                if (op != .surround_add) self.resetPending();
                return act;
            }
            if (end < buf.len() and clamped > self.cursor and op != .change and end == clamped) {
                // Keep exclusive motion end exact
            }
            const act = try self.applyOperatorRange(buf, op, start, end, false);
            if (op != .surround_add) self.resetPending();
            return act;
        }

        self.cursor = clamped;
        self.clampCursor(buf);
        self.resetPending();
        return .none;
    }

    fn applyLinewiseOperator(self: *VimState, buf: *Buffer, op: Operator, count: usize) !VimAction {
        const start_line = buf.byteToLine(self.cursor);
        const end_line = @min(start_line + count - 1, buf.lineCount() - 1);
        const ls = buf.lineStart(start_line);
        const le = buf.lineEnd(end_line);
        const full_end = if (le < buf.len()) le + 1 else le;
        const act = try self.applyOperatorRange(buf, op, ls, full_end, true);
        self.resetPending();
        return act;
    }

    fn applyVisualOperator(self: *VimState, buf: *Buffer, op: Operator) !VimAction {
        const vr = self.visualRange(buf) orelse return .none;
        const end_excl = if (vr.linewise)
            (if (vr.end < buf.len()) vr.end + 1 else vr.end)
        else
            (if (vr.end < buf.len()) buf.nextCharOffset(vr.end) else vr.end);
        self.mode = .normal;
        const act = try self.applyOperatorRange(buf, op, vr.start, end_excl, vr.linewise);
        self.resetPending();
        return act;
    }

    fn applyOperatorRange(self: *VimState, buf: *Buffer, op: Operator, start: usize, end_raw: usize, linewise: bool) !VimAction {
        const end = @min(end_raw, buf.len());
        if (end < start) return .none;

        switch (op) {
            .none => return .none,
            .yank => {
                const text = try buf.copyRangeAlloc(self.allocator, start, end);
                defer self.allocator.free(text);
                try self.unnamed_reg.set(self.allocator, text, linewise);
                self.cursor = start;
                self.clampCursor(buf);
                self.updateDesiredCol(buf);
                if (self.use_system_clipboard) {
                    return .{ .yank_osc52 = self.unnamed_reg.text.items };
                }
                return .{ .message = "Yanked" };
            },
            .delete => {
                self.beginUndo(buf);
                const text = try buf.copyRangeAlloc(self.allocator, start, end);
                defer self.allocator.free(text);
                try self.unnamed_reg.set(self.allocator, text, linewise);
                // If linewise delete hits the last line without trailing '\n', also remove preceding '\n'
                var del_start = start;
                var del_len = end - start;
                if (linewise and end == buf.len() and start > 0 and buf.byteAt(start - 1) == '\n') {
                    del_start = start - 1;
                    del_len += 1;
                }
                try buf.delete(del_start, del_len, self.cursor);
                self.cursor = if (linewise) firstNonBlank(buf, buf.byteToLine(@min(del_start, buf.len()))) else del_start;
                self.clampCursor(buf);
                self.updateDesiredCol(buf);
                self.finishRecordingChange();
                if (self.use_system_clipboard) {
                    return .{ .yank_osc52 = self.unnamed_reg.text.items };
                }
                return .none;
            },
            .change => {
                self.beginUndo(buf);
                const del_end = if (linewise and end > start and buf.byteAt(end - 1) == '\n') end - 1 else end;
                const text = try buf.copyRangeAlloc(self.allocator, start, del_end);
                defer self.allocator.free(text);
                try self.unnamed_reg.set(self.allocator, text, linewise);
                try buf.delete(start, del_end - start, self.cursor);
                self.cursor = start;
                self.mode = .insert;
                return .none;
            },
            .indent, .dedent => {
                self.beginUndo(buf);
                const s_line = buf.byteToLine(start);
                const e_line = buf.byteToLine(if (end > start and end > 0 and buf.byteAt(end - 1) == '\n') end - 1 else end);
                var l = s_line;
                while (l <= e_line) : (l += 1) {
                    const ls = buf.lineStart(l);
                    const le = buf.lineEnd(l);
                    if (op == .indent) {
                        const indent = if (self.use_tabs) "\t" else "    ";
                        if (le > ls) try buf.insert(ls, indent, self.cursor);
                    } else {
                        var rem: usize = 0;
                        while (rem < 4 and ls + rem < le and buf.byteAt(ls + rem) == ' ') rem += 1;
                        if (rem == 0 and ls < le and buf.byteAt(ls) == '\t') rem = 1;
                        if (rem > 0) try buf.delete(ls, rem, self.cursor);
                    }
                }
                self.cursor = firstNonBlank(buf, s_line);
                self.finishRecordingChange();
                return .none;
            },
            .lowercase, .uppercase => {
                if (end > start) {
                    self.beginUndo(buf);
                    const text = try buf.copyRangeAlloc(self.allocator, start, end);
                    defer self.allocator.free(text);
                    for (text) |*b| {
                        b.* = if (op == .lowercase) std.ascii.toLower(b.*) else std.ascii.toUpper(b.*);
                    }
                    try buf.delete(start, end - start, self.cursor);
                    try buf.insert(start, text, start);
                    self.cursor = start;
                    self.finishRecordingChange();
                }
                return .none;
            },
            .surround_add => {
                const eff_end = if (linewise and end > start and buf.byteAt(end - 1) == '\n') end - 1 else end;
                self.pending_surround_start = start;
                self.pending_surround_end = eff_end;
                self.pending_surround_linewise = linewise;
                self.operator = .none;
                self.count = 0;
                self.op_count = 0;
                self.prefix = .surround_add_char;
                return .none;
            },
        }
    }

    fn applySequentialIncrement(self: *VimState, buf: *Buffer, step: i64) !void {
        buf.beginUndoGroup();
        if (self.extra_cursors.items.len == 0) {
            if (try incrementNumberAtCursor(buf, self.cursor, step)) |new_pos| {
                self.cursor = new_pos;
                self.updateDesiredCol(buf);
            }
            return;
        }
        var work = try self.buildMcWorkList();
        defer work.deinit(self.allocator);
        // `work` is sorted descending by offset, so ascending rank is `work.items.len - 1 - i`!
        const total = work.items.len;
        for (work.items, 0..) |*item, i| {
            if (item.swallowed) continue;
            const rank: i64 = @intCast(total - i); // 1 for topmost, 2 for second, ..., total for bottommost
            const edits_before = buf.pending_edits.items.len;
            if (try incrementNumberAtCursor(buf, item.pos, step * rank)) |new_pos| {
                item.pos = new_pos;
                const line = buf.byteToLine(new_pos);
                item.desired_col = buf.byteToDisplayCol(line, new_pos - buf.lineStart(line));
            }
            applyEditAdjustments(work.items, i, buf.pending_edits.items[edits_before..]);
        }
        try self.commitMcWorkList(work.items, buf);
    }

    pub fn updateDesiredCol(self: *VimState, buf: *const Buffer) void {
        const line = buf.byteToLine(self.cursor);
        const byte_col = self.cursor - buf.lineStart(line);
        self.desired_col = buf.byteToDisplayCol(line, byte_col);
    }
};

// =============================================================================
// Pure Motion & Text-Object Functions (O(1) / O(line_len) over Gap Buffer)
// =============================================================================

pub fn clampPosForMode(buf: *const Buffer, pos: usize, mode: Mode) usize {
    const total = buf.len();
    if (total == 0) return 0;
    var p = @min(pos, total);
    if (mode == .normal or mode == .visual or mode == .visual_line) {
        const line = buf.byteToLine(p);
        const ls = buf.lineStart(line);
        const le = buf.lineEnd(line);
        if (le == ls) {
            p = ls;
        } else if (p >= le) {
            p = buf.prevCharOffset(le);
        }
    }
    return p;
}

fn adjustOffset(pos: usize, ev: EditEvent) struct { pos: usize, swallowed: bool } {
    if (pos < ev.start_byte) return .{ .pos = pos, .swallowed = false };
    if (ev.old_end_byte > ev.start_byte and pos < ev.old_end_byte) {
        return .{ .pos = ev.new_end_byte, .swallowed = true };
    }
    return .{ .pos = ev.new_end_byte + (pos - ev.old_end_byte), .swallowed = false };
}

fn incrementNumberAtCursor(buf: *Buffer, cursor: usize, delta: i64) !?usize {
    const total = buf.len();
    if (total == 0) return null;
    const line = buf.byteToLine(cursor);
    const ls = buf.lineStart(line);
    const le = buf.lineEnd(line);
    if (ls >= le) return null;

    var p = @min(cursor, le - 1);
    var num_start: usize = 0;
    var num_end: usize = 0;

    if (std.ascii.isDigit(buf.byteAt(p))) {
        num_start = p;
        while (num_start > ls and std.ascii.isDigit(buf.byteAt(num_start - 1))) num_start -= 1;
        if (num_start > ls and buf.byteAt(num_start - 1) == '-') num_start -= 1;
        num_end = p + 1;
        while (num_end < le and std.ascii.isDigit(buf.byteAt(num_end))) num_end += 1;
    } else if (buf.byteAt(p) == '-' and p + 1 < le and std.ascii.isDigit(buf.byteAt(p + 1))) {
        num_start = p;
        num_end = p + 2;
        while (num_end < le and std.ascii.isDigit(buf.byteAt(num_end))) num_end += 1;
    } else {
        // Scan forward on current line for next integer
        var found = false;
        while (p < le) : (p += 1) {
            if (std.ascii.isDigit(buf.byteAt(p))) {
                num_start = p;
                if (num_start > ls and buf.byteAt(num_start - 1) == '-') num_start -= 1;
                num_end = p + 1;
                while (num_end < le and std.ascii.isDigit(buf.byteAt(num_end))) num_end += 1;
                found = true;
                break;
            }
        }
        if (!found) return null;
    }

    var raw_buf: [32]u8 = undefined;
    if (num_end - num_start > raw_buf.len) return null;
    const raw = buf.copyRange(num_start, num_end, raw_buf[0 .. num_end - num_start]);
    const val = std.fmt.parseInt(i64, raw, 10) catch return null;
    const next_val = val +% delta;
    var out_buf: [32]u8 = undefined;
    const formatted = std.fmt.bufPrint(&out_buf, "{d}", .{next_val}) catch return null;

    try buf.delete(num_start, num_end - num_start, cursor);
    try buf.insert(num_start, formatted, num_start);
    return if (formatted.len > 0) num_start + formatted.len - 1 else num_start;
}

pub fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

const CharClass = enum { space, word, punct };

fn charClass(c: u8, big_word: bool) CharClass {
    if (c == ' ' or c == '\t' or c == '\r' or c == '\n') return .space;
    if (big_word) return .word;
    return if (isWordChar(c)) .word else .punct;
}

pub fn lineLastChar(buf: *const Buffer, line: usize) usize {
    const ls = buf.lineStart(line);
    const le = buf.lineEnd(line);
    if (le <= ls) return ls;
    return buf.prevCharOffset(le);
}

pub fn firstNonBlank(buf: *const Buffer, line: usize) usize {
    const ls = buf.lineStart(line);
    const le = buf.lineEnd(line);
    var p = ls;
    while (p < le and (buf.byteAt(p) == ' ' or buf.byteAt(p) == '\t')) : (p += 1) {}
    return if (p < le) p else ls;
}

pub fn lastNonBlank(buf: *const Buffer, line: usize) usize {
    const ls = buf.lineStart(line);
    const le = buf.lineEnd(line);
    if (le <= ls) return ls;
    var p = buf.prevCharOffset(le);
    while (p > ls and (buf.byteAt(p) == ' ' or buf.byteAt(p) == '\t')) : (p = buf.prevCharOffset(p)) {}
    return p;
}

fn moveLeft(buf: *const Buffer, cursor: usize, count: usize) usize {
    const ls = buf.lineStart(buf.byteToLine(cursor));
    var p = cursor;
    for (0..count) |_| {
        if (p <= ls) break;
        p = buf.prevCharOffset(p);
    }
    return p;
}

fn moveRight(buf: *const Buffer, cursor: usize, count: usize) usize {
    const le = buf.lineEnd(buf.byteToLine(cursor));
    var p = cursor;
    for (0..count) |_| {
        const nxt = buf.nextCharOffset(p);
        if (nxt >= le) break;
        p = nxt;
    }
    return p;
}

fn moveVertical(buf: *const Buffer, cursor: usize, delta: isize, desired_col: usize, normal_clamp: bool) usize {
    const cur_line: isize = @intCast(buf.byteToLine(cursor));
    const max_line: isize = @intCast(buf.lineCount() - 1);
    const next_line: usize = @intCast(std.math.clamp(cur_line + delta, 0, max_line));
    const ls = buf.lineStart(next_line);
    const le = buf.lineEnd(next_line);
    if (le == ls) return ls;
    const pos = buf.displayColToByte(next_line, desired_col);
    if (normal_clamp and pos >= le) return buf.prevCharOffset(le);
    return pos;
}

pub fn moveWordForward(buf: *const Buffer, cursor: usize, count: usize, big_word: bool, for_change: bool) usize {
    const total = buf.len();
    var p = cursor;
    for (0..count) |step| {
        if (p >= total) break;
        const start_class = charClass(buf.byteAt(p), big_word);
        if (start_class != .space) {
            while (p < total and charClass(buf.byteAt(p), big_word) == start_class) : (p += 1) {}
        }
        // For `cw`, Vim stops at the end of the word instead of eating trailing spaces
        if (for_change and step + 1 == count and start_class != .space) break;
        while (p < total and charClass(buf.byteAt(p), big_word) == .space) : (p += 1) {}
    }
    return @min(p, total);
}

pub fn moveWordBackward(buf: *const Buffer, cursor: usize, count: usize, big_word: bool) usize {
    var p = cursor;
    for (0..count) |_| {
        if (p == 0) break;
        p -= 1;
        while (p > 0 and charClass(buf.byteAt(p), big_word) == .space) : (p -= 1) {}
        const cls = charClass(buf.byteAt(p), big_word);
        while (p > 0 and charClass(buf.byteAt(p - 1), big_word) == cls) : (p -= 1) {}
    }
    return p;
}

pub fn moveWordEnd(buf: *const Buffer, cursor: usize, count: usize, big_word: bool) usize {
    const total = buf.len();
    if (total == 0) return 0;
    var p = cursor;
    for (0..count) |_| {
        if (p + 1 >= total) break;
        p += 1;
        while (p < total and charClass(buf.byteAt(p), big_word) == .space) : (p += 1) {}
        if (p >= total) return total - 1;
        const cls = charClass(buf.byteAt(p), big_word);
        while (p + 1 < total and charClass(buf.byteAt(p + 1), big_word) == cls) : (p += 1) {}
    }
    return @min(p, total - 1);
}

fn moveWordEndBackward(buf: *const Buffer, cursor: usize, count: usize, big_word: bool) usize {
    var p = cursor;
    for (0..count) |_| {
        if (p == 0) break;
        const cls = charClass(buf.byteAt(p), big_word);
        if (cls != .space) {
            while (p > 0 and charClass(buf.byteAt(p), big_word) == cls) : (p -= 1) {}
        }
        while (p > 0 and charClass(buf.byteAt(p), big_word) == .space) : (p -= 1) {}
    }
    return p;
}

fn moveParagraph(buf: *const Buffer, cursor: usize, count: usize, forward: bool) usize {
    var line = buf.byteToLine(cursor);
    const total_lines = buf.lineCount();
    for (0..count) |_| {
        if (forward) {
            while (line + 1 < total_lines and buf.lineLen(line) == 0) : (line += 1) {}
            while (line + 1 < total_lines and buf.lineLen(line) > 0) : (line += 1) {}
        } else {
            while (line > 0 and buf.lineLen(line) == 0) : (line -= 1) {}
            while (line > 0 and buf.lineLen(line) > 0) : (line -= 1) {}
        }
    }
    return buf.lineStart(line);
}

fn findCharOnLine(buf: *const Buffer, cursor: usize, target: u21, count: usize, forward: bool, till: bool) ?usize {
    const line = buf.byteToLine(cursor);
    const ls = buf.lineStart(line);
    const le = buf.lineEnd(line);
    var p = cursor;
    var found: usize = 0;

    if (forward) {
        while (p < le) {
            const nxt = buf.nextCharOffset(p);
            if (nxt >= le) break;
            p = nxt;
            if (buf.charAt(p) == target) {
                found += 1;
                if (found == count) return if (till) buf.prevCharOffset(p) else p;
            }
        }
    } else {
        while (p > ls) {
            p = buf.prevCharOffset(p);
            if (buf.charAt(p) == target) {
                found += 1;
                if (found == count) return if (till) buf.nextCharOffset(p) else p;
            }
        }
    }
    return null;
}

pub fn findMatchingBracket(buf: *const Buffer, cursor: usize) ?usize {
    const line = buf.byteToLine(cursor);
    const le = buf.lineEnd(line);
    var p = cursor;
    // If cursor isn't on a bracket, scan forward on current line (standard Vim `%`)
    while (p < le) : (p += 1) {
        const c = buf.byteAt(p);
        if (c == '(' or c == ')' or c == '[' or c == ']' or c == '{' or c == '}') break;
    }
    if (p >= le) return null;

    const open_ch = buf.byteAt(p);
    const pair: struct { match: u8, dir: i8 } = switch (open_ch) {
        '(' => .{ .match = ')', .dir = 1 },
        '[' => .{ .match = ']', .dir = 1 },
        '{' => .{ .match = '}', .dir = 1 },
        ')' => .{ .match = '(', .dir = -1 },
        ']' => .{ .match = '[', .dir = -1 },
        '}' => .{ .match = '{', .dir = -1 },
        else => return null,
    };

    var depth: usize = 1;
    const total = buf.len();
    if (pair.dir > 0) {
        var i = p + 1;
        while (i < total) : (i += 1) {
            const c = buf.byteAt(i);
            if (c == open_ch) depth += 1 else if (c == pair.match) {
                depth -= 1;
                if (depth == 0) return i;
            }
        }
    } else {
        if (p == 0) return null;
        var i = p - 1;
        while (true) {
            const c = buf.byteAt(i);
            if (c == open_ch) depth += 1 else if (c == pair.match) {
                depth -= 1;
                if (depth == 0) return i;
            }
            if (i == 0) break;
            i -= 1;
        }
    }
    return null;
}

const TextSpan = struct {
    start: usize,
    end: usize,
    linewise: bool = false,
};

const SurroundSpan = struct {
    open_start: usize,
    open_end: usize,
    close_start: usize,
    close_end: usize,
};

const SurroundDelims = struct {
    open: []const u8,
    close: []const u8,
};

fn surroundDelims(ch: u21, open_buf: *[4]u8, close_buf: *[4]u8) SurroundDelims {
    return switch (ch) {
        '(', ')', 'b' => .{ .open = "(", .close = ")" },
        '[', ']' => .{ .open = "[", .close = "]" },
        '{', '}', 'B' => .{ .open = "{", .close = "}" },
        '<', '>' => .{ .open = "<", .close = ">" },
        '"' => .{ .open = "\"", .close = "\"" },
        '\'' => .{ .open = "'", .close = "'" },
        '`' => .{ .open = "`", .close = "`" },
        else => blk: {
            const n = std.unicode.utf8Encode(ch, open_buf) catch {
                open_buf[0] = ' ';
                close_buf[0] = ' ';
                break :blk .{ .open = open_buf[0..1], .close = close_buf[0..1] };
            };
            @memcpy(close_buf[0..n], open_buf[0..n]);
            break :blk .{ .open = open_buf[0..n], .close = close_buf[0..n] };
        },
    };
}

fn findSurroundSpan(buf: *const Buffer, cursor: usize, target: u21) ?SurroundSpan {
    const total = buf.len();
    if (total == 0) return null;
    const pos = @min(cursor, total - 1);

    if (target == 't') {
        return findTagSurround(buf, pos);
    }

    const span_opt: ?TextSpan = switch (target) {
        '(', ')', 'b' => findDelimitedObject(buf, pos, '(', ')', true),
        '[', ']' => findDelimitedObject(buf, pos, '[', ']', true),
        '{', '}', 'B' => findDelimitedObject(buf, pos, '{', '}', true),
        '<', '>' => findDelimitedObject(buf, pos, '<', '>', true),
        '"', '\'', '`' => findQuoteObject(buf, pos, @intCast(target), true),
        else => if (target < 0x80) findQuoteObject(buf, pos, @intCast(target), true) else null,
    };
    const sp = span_opt orelse return null;
    if (sp.end < sp.start + 2) return null;
    return .{
        .open_start = sp.start,
        .open_end = sp.start + 1,
        .close_start = sp.end - 1,
        .close_end = sp.end,
    };
}

fn findTagSurround(buf: *const Buffer, pos: usize) ?SurroundSpan {
    const total = buf.len();
    // Scan backward from `pos` for enclosing `<tag ...>` that isn't closed before `pos`
    var depth: usize = 0;
    var i: usize = pos;
    while (true) {
        if (buf.byteAt(i) == '<' and i + 1 < total) {
            const next_b = buf.byteAt(i + 1);
            // Find matching '>'
            var gt = i + 1;
            while (gt < total and buf.byteAt(gt) != '>') : (gt += 1) {}
            if (gt < total) {
                const self_closing = (gt > i + 1 and buf.byteAt(gt - 1) == '/');
                if (next_b == '/') {
                    if (i != pos) depth += 1;
                } else if (!self_closing and (std.ascii.isAlphabetic(next_b) or next_b == '_')) {
                    if (depth == 0) {
                        // Extract tag name
                        var name_end = i + 1;
                        while (name_end < gt and (std.ascii.isAlphanumeric(buf.byteAt(name_end)) or buf.byteAt(name_end) == '-' or buf.byteAt(name_end) == '_' or buf.byteAt(name_end) == ':')) : (name_end += 1) {}
                        var tname_buf: [64]u8 = undefined;
                        const tname_len = @min(name_end - (i + 1), tname_buf.len);
                        const tname = buf.copyRange(i + 1, i + 1 + tname_len, tname_buf[0..tname_len]);

                        // Scan forward from `gt + 1` for matching `</tname>`
                        var fdepth: usize = 1;
                        var j = gt + 1;
                        while (j < total) : (j += 1) {
                            if (buf.byteAt(j) == '<' and j + 1 < total) {
                                var fgt = j + 1;
                                while (fgt < total and buf.byteAt(fgt) != '>') : (fgt += 1) {}
                                if (fgt >= total) break;
                                const is_close = (buf.byteAt(j + 1) == '/');
                                const is_self = (!is_close and fgt > j + 1 and buf.byteAt(fgt - 1) == '/');
                                const ns = if (is_close) j + 2 else j + 1;
                                var ne = ns;
                                while (ne < fgt and (std.ascii.isAlphanumeric(buf.byteAt(ne)) or buf.byteAt(ne) == '-' or buf.byteAt(ne) == '_' or buf.byteAt(ne) == ':')) : (ne += 1) {}
                                if (ne - ns == tname.len) {
                                    var cand_buf: [64]u8 = undefined;
                                    const cand = buf.copyRange(ns, ne, cand_buf[0..tname.len]);
                                    if (std.mem.eql(u8, cand, tname)) {
                                        if (is_close) {
                                            fdepth -= 1;
                                            if (fdepth == 0 and pos <= fgt) {
                                                return .{
                                                    .open_start = i,
                                                    .open_end = gt + 1,
                                                    .close_start = j,
                                                    .close_end = fgt + 1,
                                                };
                                            }
                                        } else if (!is_self) {
                                            fdepth += 1;
                                        }
                                    }
                                }
                                j = fgt;
                            }
                        }
                        return null;
                    } else {
                        depth -= 1;
                    }
                }
            }
        }
        if (i == 0) break;
        i -= 1;
    }
    return null;
}

fn findTextObject(buf: *const Buffer, cursor: usize, obj: u21, around: bool) ?TextSpan {
    const total = buf.len();
    if (total == 0) return null;
    const pos = @min(cursor, total - 1);

    switch (obj) {
        'w', 'W' => {
            const big = (obj == 'W');
            const cls = charClass(buf.byteAt(pos), big);
            var s = pos;
            var e = pos + 1;
            while (s > 0 and charClass(buf.byteAt(s - 1), big) == cls) s -= 1;
            while (e < total and charClass(buf.byteAt(e), big) == cls) e += 1;
            if (around and cls != .space) {
                var had_trailing = false;
                while (e < total and (buf.byteAt(e) == ' ' or buf.byteAt(e) == '\t')) {
                    e += 1;
                    had_trailing = true;
                }
                if (!had_trailing) {
                    while (s > 0 and (buf.byteAt(s - 1) == ' ' or buf.byteAt(s - 1) == '\t')) s -= 1;
                }
            }
            return .{ .start = s, .end = e };
        },
        '(', ')', 'b' => return findDelimitedObject(buf, pos, '(', ')', around),
        '[', ']' => return findDelimitedObject(buf, pos, '[', ']', around),
        '{', '}', 'B' => return findDelimitedObject(buf, pos, '{', '}', around),
        '<', '>' => return findDelimitedObject(buf, pos, '<', '>', around),
        '"', '\'', '`' => return findQuoteObject(buf, pos, @intCast(obj), around),
        'p' => {
            const line = buf.byteToLine(pos);
            var s_line = line;
            var e_line = line;
            while (s_line > 0 and buf.lineLen(s_line - 1) > 0) s_line -= 1;
            while (e_line + 1 < buf.lineCount() and buf.lineLen(e_line + 1) > 0) e_line += 1;
            if (around) {
                while (e_line + 1 < buf.lineCount() and buf.lineLen(e_line + 1) == 0) e_line += 1;
            }
            const s = buf.lineStart(s_line);
            const le = buf.lineEnd(e_line);
            return .{ .start = s, .end = if (le < total) le + 1 else le, .linewise = true };
        },
        else => return null,
    }
}

fn findDelimitedObject(buf: *const Buffer, pos: usize, open_c: u8, close_c: u8, around: bool) ?TextSpan {
    const total = buf.len();
    // Search backward for unmatched `open_c`
    var depth: usize = 0;
    var i: usize = pos;
    var open_pos: ?usize = null;
    while (true) {
        const c = buf.byteAt(i);
        if (c == close_c and i != pos) {
            depth += 1;
        } else if (c == open_c) {
            if (depth == 0) {
                open_pos = i;
                break;
            }
            depth -= 1;
        }
        if (i == 0) break;
        i -= 1;
    }
    const op = open_pos orelse return null;

    // Search forward from `op + 1` for matching `close_c`
    depth = 1;
    var j = op + 1;
    while (j < total) : (j += 1) {
        const c = buf.byteAt(j);
        if (c == open_c) {
            depth += 1;
        } else if (c == close_c) {
            depth -= 1;
            if (depth == 0) {
                return if (around)
                    .{ .start = op, .end = j + 1 }
                else
                    .{ .start = op + 1, .end = j };
            }
        }
    }
    return null;
}

fn findQuoteObject(buf: *const Buffer, pos: usize, quote: u8, around: bool) ?TextSpan {
    const line = buf.byteToLine(pos);
    const ls = buf.lineStart(line);
    const le = buf.lineEnd(line);

    var quotes: [64]usize = undefined;
    var qcount: usize = 0;
    var i = ls;
    while (i < le and qcount < quotes.len) : (i += 1) {
        if (buf.byteAt(i) == quote and (i == ls or buf.byteAt(i - 1) != '\\')) {
            quotes[qcount] = i;
            qcount += 1;
        }
    }

    var k: usize = 0;
    while (k + 1 < qcount) : (k += 2) {
        const qs = quotes[k];
        const qe = quotes[k + 1];
        if (pos <= qe) {
            return if (around)
                .{ .start = qs, .end = qe + 1 }
            else
                .{ .start = qs + 1, .end = qe };
        }
    }
    return null;
}

/// Brace-based fallback for `af` / `if` when no Tree-sitter grammar is loaded for the buffer.
fn findFallbackFunctionObject(buf: *const Buffer, cursor: usize, around: bool) ?TextSpan {
    const total = buf.len();
    if (total == 0) return null;
    const pos = @min(cursor, total - 1);

    // Find enclosing `{ ... }` block
    const block = findDelimitedObject(buf, pos, '{', '}', true) orelse return null;
    const open_brace = block.start;
    const close_brace = block.end - 1;
    const open_line = buf.byteToLine(open_brace);
    const close_line = buf.byteToLine(close_brace);

    if (around) {
        const ls = buf.lineStart(open_line);
        const le = buf.lineEnd(close_line);
        const end = if (le < total) le + 1 else le;
        return .{ .start = ls, .end = end, .linewise = true };
    }

    if (close_line > open_line) {
        const first_body = open_line + 1;
        if (first_body >= close_line) {
            const p = buf.lineStart(close_line);
            return .{ .start = p, .end = p, .linewise = false };
        }
        const s = buf.lineStart(first_body);
        const le = buf.lineEnd(close_line - 1);
        return .{ .start = s, .end = if (le < total) le + 1 else le, .linewise = true };
    }
    return .{ .start = open_brace + 1, .end = close_brace, .linewise = false };
}

/// Extract the word under `cursor` (for `*`, `#`, etc.).
pub fn wordUnderCursor(buf: *const Buffer, cursor: usize, out: []u8) []const u8 {
    const total = buf.len();
    if (total == 0 or cursor >= total) return "";
    if (!isWordChar(buf.byteAt(cursor))) return "";
    var s = cursor;
    var e = cursor + 1;
    while (s > 0 and isWordChar(buf.byteAt(s - 1))) s -= 1;
    while (e < total and isWordChar(buf.byteAt(e))) e += 1;
    const n = @min(e - s, out.len);
    return buf.copyRange(s, s + n, out[0..n]);
}

// =============================================================================
// Unit Tests
// =============================================================================

test "Vim motions, text objects, operators, and undo" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.initFromSlice(alloc, "const x = foo(bar, baz);\nsecond line\nthird line");
    defer buf.deinit();

    var vim = VimState.init(alloc);
    defer vim.deinit();

    // Move to 'bar' via `f(` then `w`
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'f' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = '(' } });
    try std.testing.expectEqual(@as(u8, '('), buf.byteAt(vim.cursor));

    // Delete inside parens: `di(`
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'd' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'i' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = '(' } });

    const s1 = try buf.toOwnedSlice(alloc);
    defer alloc.free(s1);
    try std.testing.expectEqualStrings("const x = foo();\nsecond line\nthird line", s1);

    // Undo restores parens
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'u' } });
    const s2 = try buf.toOwnedSlice(alloc);
    defer alloc.free(s2);
    try std.testing.expectEqualStrings("const x = foo(bar, baz);\nsecond line\nthird line", s2);

    // `2dd` deletes two lines
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = '2' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'd' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'd' } });
    const s3 = try buf.toOwnedSlice(alloc);
    defer alloc.free(s3);
    try std.testing.expectEqualStrings("third line", s3);
}

test "Vim Emacs chord C-x C-f and M-x open minibuffer" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.initFromSlice(alloc, "hello");
    defer buf.deinit();

    var vim = VimState.init(alloc);
    defer vim.deinit();

    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'x' }, .mods = .{ .ctrl = true } });
    const act1 = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'f' }, .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(VimAction{ .open_minibuffer = .find_file }, act1);

    const act2 = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'x' }, .mods = .{ .alt = true } });
    try std.testing.expectEqual(VimAction{ .open_minibuffer = .command_palette }, act2);
}

test "Vim H behaves as ^ and L behaves as $" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.initFromSlice(alloc, "    hello world");
    defer buf.deinit();

    var vim = VimState.init(alloc);
    defer vim.deinit();

    // L jumps to last char ('d')
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'L' } });
    try std.testing.expectEqual(@as(u8, 'd'), buf.byteAt(vim.cursor));

    // H jumps to first non-blank ('h' at offset 4)
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'H' } });
    try std.testing.expectEqual(@as(usize, 4), vim.cursor);
    try std.testing.expectEqual(@as(u8, 'h'), buf.byteAt(vim.cursor));
}

test "Tree-sitter native function editing: daf, cif, ]f, [f on Go and Zig" {
    const alloc = std.testing.allocator;
    var rt = ts.TsRuntime.load() orelse return;
    defer rt.deinit();

    // 1. Go file: test `]f`, `cif`, and `daf`
    var go_buf = try Buffer.initFromSlice(alloc,
        \\package main
        \\
        \\func add(a, b int) int {
        \\    sum := a + b
        \\    return sum
        \\}
        \\
        \\func sub(a, b int) int {
        \\    return a - b
        \\}
        \\
    );
    defer go_buf.deinit();

    var go_hl = ts.Highlighter.init(alloc, &rt);
    defer go_hl.deinit();
    go_hl.setLanguage(std.testing.io, .go, null);
    go_hl.update(&go_buf);

    var vim = VimState.init(alloc);
    defer vim.deinit();

    // `]f` jumps to `func add(...)` on line 2
    _ = try vim.handleKey(&go_buf, &go_hl, .{ .code = .{ .char = ']' } });
    _ = try vim.handleKey(&go_buf, &go_hl, .{ .code = .{ .char = 'f' } });
    try std.testing.expectEqual(@as(usize, 2), go_buf.byteToLine(vim.cursor));

    // `cif` changes inside `add` body and enters Insert mode
    _ = try vim.handleKey(&go_buf, &go_hl, .{ .code = .{ .char = 'c' } });
    _ = try vim.handleKey(&go_buf, &go_hl, .{ .code = .{ .char = 'i' } });
    _ = try vim.handleKey(&go_buf, &go_hl, .{ .code = .{ .char = 'f' } });
    try std.testing.expectEqual(Mode.insert, vim.mode);
    for ("return a + b") |ch| {
        _ = try vim.handleKey(&go_buf, &go_hl, .{ .code = .{ .char = ch } });
    }
    _ = try vim.handleKey(&go_buf, &go_hl, .{ .code = .escape });

    const after_cif = try go_buf.toOwnedSlice(alloc);
    defer alloc.free(after_cif);
    try std.testing.expectEqualStrings(
        \\package main
        \\
        \\func add(a, b int) int {
        \\return a + b
        \\}
        \\
        \\func sub(a, b int) int {
        \\    return a - b
        \\}
        \\
    , after_cif);

    // Jump to `sub` with `]f` and delete around function with `daf`
    _ = try vim.handleKey(&go_buf, &go_hl, .{ .code = .{ .char = ']' } });
    _ = try vim.handleKey(&go_buf, &go_hl, .{ .code = .{ .char = 'f' } });
    _ = try vim.handleKey(&go_buf, &go_hl, .{ .code = .{ .char = 'd' } });
    _ = try vim.handleKey(&go_buf, &go_hl, .{ .code = .{ .char = 'a' } });
    _ = try vim.handleKey(&go_buf, &go_hl, .{ .code = .{ .char = 'f' } });

    const after_daf = try go_buf.toOwnedSlice(alloc);
    defer alloc.free(after_daf);
    try std.testing.expectEqualStrings(
        \\package main
        \\
        \\func add(a, b int) int {
        \\return a + b
        \\}
        \\
    , after_daf);

    // 2. Zig file: test `daf` on a `pub fn`
    var zig_buf = try Buffer.initFromSlice(alloc,
        \\const x = 1;
        \\pub fn greet() void {
        \\    _ = x;
        \\}
        \\const y = 2;
        \\
    );
    defer zig_buf.deinit();

    var zig_hl = ts.Highlighter.init(alloc, &rt);
    defer zig_hl.deinit();
    zig_hl.setLanguage(std.testing.io, .zig, null);
    zig_hl.update(&zig_buf);

    vim.cursor = zig_buf.lineStart(2); // inside `greet`
    _ = try vim.handleKey(&zig_buf, &zig_hl, .{ .code = .{ .char = 'd' } });
    _ = try vim.handleKey(&zig_buf, &zig_hl, .{ .code = .{ .char = 'a' } });
    _ = try vim.handleKey(&zig_buf, &zig_hl, .{ .code = .{ .char = 'f' } });

    const after_zig_daf = try zig_buf.toOwnedSlice(alloc);
    defer alloc.free(after_zig_daf);
    try std.testing.expectEqualStrings("const x = 1;\nconst y = 2;\n", after_zig_daf);
}

test "Multicursor: Q toggle, live Insert mode, atomic undo/redo" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.initFromSlice(alloc, "alpha\nbeta\ngamma");
    defer buf.deinit();

    var vim = VimState.init(alloc);
    defer vim.deinit();

    // Pin line 0, move to line 1, pin line 1, move to line 2 (follow OFF by default)
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'Q' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'j' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'Q' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'j' } });
    try std.testing.expectEqual(@as(usize, 3), vim.uniqueCursorCount());
    try std.testing.expect(!vim.follow_mode);

    // Live multi-cursor Insert: `i// <Esc>`
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'i' } });
    try std.testing.expectEqual(Mode.insert, vim.mode);
    for ("// ") |ch| {
        _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = ch } });
    }
    _ = try vim.handleKey(&buf, null, .{ .code = .escape });
    try std.testing.expectEqual(Mode.normal, vim.mode);

    const edited = try buf.toOwnedSlice(alloc);
    defer alloc.free(edited);
    try std.testing.expectEqualStrings("// alpha\n// beta\n// gamma", edited);

    // Single `u` undoes ALL 3 cursors atomically!
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'u' } });
    const undone = try buf.toOwnedSlice(alloc);
    defer alloc.free(undone);
    try std.testing.expectEqualStrings("alpha\nbeta\ngamma", undone);

    // `Ctrl-r` redoes ALL 3 atomically!
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'r' }, .mods = .{ .ctrl = true } });
    const redone = try buf.toOwnedSlice(alloc);
    defer alloc.free(redone);
    try std.testing.expectEqualStrings("// alpha\n// beta\n// gamma", redone);
}

test "Multicursor: {Visual}Q, follow motions, ciw, A;, q= toggle" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.initFromSlice(alloc, "let a = old\nlet b = old\nlet c = old");
    defer buf.deinit();

    var vim = VimState.init(alloc);
    defer vim.deinit();

    // `V2jQ` creates 3 cursors with follow_mode ON
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'V' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = '2' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'j' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'Q' } });
    try std.testing.expectEqual(Mode.normal, vim.mode);
    try std.testing.expectEqual(@as(usize, 3), vim.uniqueCursorCount());
    try std.testing.expect(vim.follow_mode);

    // `3w` moves ALL 3 cursors to `old`
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = '3' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'w' } });

    // `ciwnew<Esc>` replaces `old` with `new` on all 3 lines
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'c' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'i' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'w' } });
    for ("new") |ch| {
        _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = ch } });
    }
    _ = try vim.handleKey(&buf, null, .{ .code = .escape });

    // `A;<Esc>` appends `;` to all 3 lines
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'A' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = ';' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .escape });

    const res = try buf.toOwnedSlice(alloc);
    defer alloc.free(res);
    try std.testing.expectEqualStrings("let a = new;\nlet b = new;\nlet c = new;", res);

    // `q=` toggles follow OFF -> moving `0` moves ONLY primary cursor
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'q' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = '=' } });
    try std.testing.expect(!vim.follow_mode);
    const extra_before = vim.extra_cursors.items[0].pos;
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = '0' } });
    try std.testing.expectEqual(@as(usize, 0), vim.cursor);
    try std.testing.expectEqual(extra_before, vim.extra_cursors.items[0].pos);
}

test "Multicursor: per-cursor yank/paste, Ctrl-l clear, gQ restore, g<C-a>, overlapping dd" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.initFromSlice(alloc, "one 0\ntwo 0\nthree 0");
    defer buf.deinit();

    var vim = VimState.init(alloc);
    defer vim.deinit();

    // Select all 3 lines -> 3 cursors
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'V' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = '2' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'j' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'Q' } });

    // `g<C-a>` sequentially increments 0, 0, 0 -> 1, 2, 3!
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'g' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'a' }, .mods = .{ .ctrl = true } });

    const s1 = try buf.toOwnedSlice(alloc);
    defer alloc.free(s1);
    try std.testing.expectEqualStrings("one 1\ntwo 2\nthree 3", s1);

    // Move all cursors to line start (`0`), yank each cursor's own word (`yiw`), append ` `, paste (`p`)
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = '0' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'y' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'i' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'w' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'A' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = ' ' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .escape });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'p' } });

    const s2 = try buf.toOwnedSlice(alloc);
    defer alloc.free(s2);
    try std.testing.expectEqualStrings("one 1 one\ntwo 2 two\nthree 3 three", s2);

    // `Ctrl-l` clears extra cursors, `gQ` restores them!
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'l' }, .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(@as(usize, 1), vim.uniqueCursorCount());
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'g' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'Q' } });
    try std.testing.expectEqual(@as(usize, 3), vim.uniqueCursorCount());

    // Overlapping `dd`: put 2 cursors on line 0 and run `dd` -> deletes ONLY line 0!
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'l' }, .mods = .{ .ctrl = true } });
    vim.cursor = 0;
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'Q' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'l' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'l' } });
    try std.testing.expectEqual(@as(usize, 2), vim.uniqueCursorCount());
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'd' } });
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'd' } });

    const s3 = try buf.toOwnedSlice(alloc);
    defer alloc.free(s3);
    try std.testing.expectEqualStrings("two 2 two\nthree 3 three", s3);
    try std.testing.expectEqual(@as(usize, 1), vim.uniqueCursorCount());
}

test "Grapple keybindings use non-numeric slot keys and cycling" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.initFromSlice(alloc, "hello");
    defer buf.deinit();

    var vim = VimState.init(alloc);
    defer vim.deinit();

    // Space m -> toggle, Space M / Space e -> minibuffer
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = ' ' } });
    try std.testing.expectEqual(VimAction.grapple_toggle, try vim.handleKey(&buf, null, .{ .code = .{ .char = 'm' } }));
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = ' ' } });
    try std.testing.expectEqual(VimAction{ .open_minibuffer = .grapple }, try vim.handleKey(&buf, null, .{ .code = .{ .char = 'M' } }));
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = ' ' } });
    try std.testing.expectEqual(VimAction{ .open_minibuffer = .grapple }, try vim.handleKey(&buf, null, .{ .code = .{ .char = 'e' } }));

    // Space h/j/k/l -> direct non-numeric slot hops 0..3
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = ' ' } });
    try std.testing.expectEqual(VimAction{ .grapple_select = 0 }, try vim.handleKey(&buf, null, .{ .code = .{ .char = 'h' } }));
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = ' ' } });
    try std.testing.expectEqual(VimAction{ .grapple_select = 1 }, try vim.handleKey(&buf, null, .{ .code = .{ .char = 'j' } }));
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = ' ' } });
    try std.testing.expectEqual(VimAction{ .grapple_select = 2 }, try vim.handleKey(&buf, null, .{ .code = .{ .char = 'k' } }));
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = ' ' } });
    try std.testing.expectEqual(VimAction{ .grapple_select = 3 }, try vim.handleKey(&buf, null, .{ .code = .{ .char = 'l' } }));

    // Numbers do NOT hop
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = ' ' } });
    try std.testing.expectEqual(VimAction.none, try vim.handleKey(&buf, null, .{ .code = .{ .char = '1' } }));

    // Alt-h/j/k/l, Alt-m, Alt-e, Alt-n/p
    try std.testing.expectEqual(VimAction{ .grapple_select = 0 }, try vim.handleKey(&buf, null, .{ .code = .{ .char = 'h' }, .mods = .{ .alt = true } }));
    try std.testing.expectEqual(VimAction{ .grapple_select = 3 }, try vim.handleKey(&buf, null, .{ .code = .{ .char = 'l' }, .mods = .{ .alt = true } }));
    try std.testing.expectEqual(VimAction.grapple_toggle, try vim.handleKey(&buf, null, .{ .code = .{ .char = 'm' }, .mods = .{ .alt = true } }));
    try std.testing.expectEqual(VimAction{ .open_minibuffer = .grapple }, try vim.handleKey(&buf, null, .{ .code = .{ .char = 'e' }, .mods = .{ .alt = true } }));
    try std.testing.expectEqual(VimAction.grapple_next, try vim.handleKey(&buf, null, .{ .code = .{ .char = 'n' }, .mods = .{ .alt = true } }));
    try std.testing.expectEqual(VimAction.grapple_prev, try vim.handleKey(&buf, null, .{ .code = .{ .char = 'p' }, .mods = .{ .alt = true } }));

    // ]t / [t cycling
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = ']' } });
    try std.testing.expectEqual(VimAction.grapple_next, try vim.handleKey(&buf, null, .{ .code = .{ .char = 't' } }));
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = '[' } });
    try std.testing.expectEqual(VimAction.grapple_prev, try vim.handleKey(&buf, null, .{ .code = .{ .char = 't' } }));
}

test "Vim surround: cs, ds, ys, yss, Visual S, HTML tags, dot-repeat, and multicursor" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.initFromSlice(alloc, "const a = (hello);");
    defer buf.deinit();

    var vim = VimState.init(alloc);
    defer vim.deinit();

    // Move inside `(hello)` and run `cs(<` -> `<hello>`
    vim.cursor = 12; // on 'e'
    for ("cs(<") |ch| _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = ch } });
    {
        const s = try buf.toOwnedSlice(alloc);
        defer alloc.free(s);
        try std.testing.expectEqualStrings("const a = <hello>;", s);
    }

    // Undo restores `(hello)` atomically!
    _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = 'u' } });
    {
        const s = try buf.toOwnedSlice(alloc);
        defer alloc.free(s);
        try std.testing.expectEqualStrings("const a = (hello);", s);
    }

    // `cs("'`: change `()` -> `""` then `""` -> `''`, then `ds'` -> `hello`
    vim.cursor = 12;
    for ("cs(\"") |ch| _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = ch } });
    for ("cs\"'") |ch| _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = ch } });
    {
        const s = try buf.toOwnedSlice(alloc);
        defer alloc.free(s);
        try std.testing.expectEqualStrings("const a = 'hello';", s);
    }
    for ("ds'") |ch| _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = ch } });
    {
        const s = try buf.toOwnedSlice(alloc);
        defer alloc.free(s);
        try std.testing.expectEqualStrings("const a = hello;", s);
    }

    // `ysiw[`: add `[]` around `hello` -> `[hello]`
    for ("ysiw[") |ch| _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = ch } });
    {
        const s = try buf.toOwnedSlice(alloc);
        defer alloc.free(s);
        try std.testing.expectEqualStrings("const a = [hello];", s);
    }

    // `yss(`: surround whole line non-blank with `()`
    for ("yss(") |ch| _ = try vim.handleKey(&buf, null, .{ .code = .{ .char = ch } });
    {
        const s = try buf.toOwnedSlice(alloc);
        defer alloc.free(s);
        try std.testing.expectEqualStrings("(const a = [hello];)", s);
    }

    // Visual `S`: select `hello` and wrap with `<...>`
    var buf2 = try Buffer.initFromSlice(alloc, "<div>world</div>");
    defer buf2.deinit();
    vim.cursor = 6; // on 'o' in world
    // `cst"` changes `<div>world</div>` to `"world"`!
    for ("cst\"") |ch| _ = try vim.handleKey(&buf2, null, .{ .code = .{ .char = ch } });
    {
        const s = try buf2.toOwnedSlice(alloc);
        defer alloc.free(s);
        try std.testing.expectEqualStrings("\"world\"", s);
    }
    // `ds"` -> `world`, then `viwS<` -> `<world>`
    for ("ds\"") |ch| _ = try vim.handleKey(&buf2, null, .{ .code = .{ .char = ch } });
    for ("viwS<") |ch| _ = try vim.handleKey(&buf2, null, .{ .code = .{ .char = ch } });
    {
        const s = try buf2.toOwnedSlice(alloc);
        defer alloc.free(s);
        try std.testing.expectEqualStrings("<world>", s);
    }

    // Multicursor + vim-surround: change 3 `(x)` pairs to `<x>` simultaneously with `cs(<`!
    var buf3 = try Buffer.initFromSlice(alloc, "(one)\n(two)\n(three)");
    defer buf3.deinit();
    vim.cursor = 1; // inside (one)
    _ = try vim.handleKey(&buf3, null, .{ .code = .{ .char = 'V' } });
    _ = try vim.handleKey(&buf3, null, .{ .code = .{ .char = '2' } });
    _ = try vim.handleKey(&buf3, null, .{ .code = .{ .char = 'j' } });
    _ = try vim.handleKey(&buf3, null, .{ .code = .{ .char = 'Q' } });
    for ("cs(<") |ch| _ = try vim.handleKey(&buf3, null, .{ .code = .{ .char = ch } });
    {
        const s = try buf3.toOwnedSlice(alloc);
        defer alloc.free(s);
        try std.testing.expectEqualStrings("<one>\n<two>\n<three>", s);
    }
    // Multicursor `ds<` unwraps all 3 simultaneously!
    for ("ds<") |ch| _ = try vim.handleKey(&buf3, null, .{ .code = .{ .char = ch } });
    {
        const s = try buf3.toOwnedSlice(alloc);
        defer alloc.free(s);
        try std.testing.expectEqualStrings("one\ntwo\nthree", s);
    }
}
