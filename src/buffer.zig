const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Point = struct {
    row: u32 = 0,
    col: u32 = 0,
};

pub const EditEvent = struct {
    start_byte: usize,
    old_end_byte: usize,
    new_end_byte: usize,
    start_point: Point,
    old_end_point: Point,
    new_end_point: Point,
};

pub const UndoOp = struct {
    pos: usize,
    deleted: []u8,
    inserted: []u8,
    cursor_before: usize,
    cursor_after: usize,
    group: u64,
};

/// High-performance Gap Buffer with an O(1)-amortized Gap Line-Offset Table
/// and SIMD newline indexing.
///
/// Key invariants:
/// - Logical text is `data[0..gap_start] ++ data[gap_end..data.len]`.
/// - `nl_before` stores ascending logical (= raw) offsets of every `'\n'` in `data[0..gap_start]`.
/// - `nl_after` stores distances-from-end (`data.len - raw_idx`) of every `'\n'` in
///   `data[gap_end..data.len]`, in **descending** distance order (so the earliest newline
///   after the gap is at the tail of `nl_after`, enabling O(1) pop/push across the gap).
/// - Because `data.len - raw_idx` is preserved across both gap edits and buffer growth,
///   typing on any line updates ZERO trailing line offsets.
pub const Buffer = struct {
    allocator: Allocator,
    data: []u8,
    gap_start: usize,
    gap_end: usize,

    nl_before: std.ArrayList(usize),
    nl_after: std.ArrayList(usize),

    undo_stack: std.ArrayList(UndoOp),
    redo_stack: std.ArrayList(UndoOp),
    undo_group: u64,
    recording_undo: bool,

    // Monotonic revision counter (incremented on every mutation) for caching/LSP/TS.
    version: u64,
    dirty: bool,
    file_path: ?[]u8,
    pending_edits: std.ArrayList(EditEvent),

    pub const tab_width: usize = 4;
    const initial_gap: usize = 4096;

    pub inline fn nextTabStop(visual_col: usize) usize {
        return tab_width - (visual_col % tab_width);
    }

    pub fn init(allocator: Allocator) !Buffer {
        const data = try allocator.alloc(u8, initial_gap);
        return .{
            .allocator = allocator,
            .data = data,
            .gap_start = 0,
            .gap_end = initial_gap,
            .nl_before = .empty,
            .nl_after = .empty,
            .undo_stack = .empty,
            .redo_stack = .empty,
            .undo_group = 1,
            .recording_undo = true,
            .version = 1,
            .dirty = false,
            .file_path = null,
            .pending_edits = .empty,
        };
    }

    pub fn initFromSlice(allocator: Allocator, content: []const u8) !Buffer {
        const gap = initial_gap;
        const cap = content.len + gap;
        const data = try allocator.alloc(u8, cap);
        @memcpy(data[0..content.len], content);

        var buf = Buffer{
            .allocator = allocator,
            .data = data,
            .gap_start = content.len,
            .gap_end = cap,
            .nl_before = .empty,
            .nl_after = .empty,
            .undo_stack = .empty,
            .redo_stack = .empty,
            .undo_group = 1,
            .recording_undo = true,
            .version = 1,
            .dirty = false,
            .file_path = null,
            .pending_edits = .empty,
        };
        try buf.indexNewlinesBefore(content, 0);
        return buf;
    }

    pub fn deinit(self: *Buffer) void {
        self.allocator.free(self.data);
        self.nl_before.deinit(self.allocator);
        self.nl_after.deinit(self.allocator);
        self.clearUndoList(&self.undo_stack);
        self.undo_stack.deinit(self.allocator);
        self.clearUndoList(&self.redo_stack);
        self.redo_stack.deinit(self.allocator);
        self.pending_edits.deinit(self.allocator);
        if (self.file_path) |p| self.allocator.free(p);
    }

    fn clearUndoList(self: *Buffer, list: *std.ArrayList(UndoOp)) void {
        for (list.items) |op| {
            if (op.deleted.len > 0) self.allocator.free(op.deleted);
            if (op.inserted.len > 0) self.allocator.free(op.inserted);
        }
        list.clearRetainingCapacity();
    }

    pub fn setFilePath(self: *Buffer, path: []const u8) !void {
        if (self.file_path) |old| self.allocator.free(old);
        self.file_path = try self.allocator.dupe(u8, path);
    }

    pub inline fn len(self: *const Buffer) usize {
        return self.data.len - (self.gap_end - self.gap_start);
    }

    pub inline fn gapLen(self: *const Buffer) usize {
        return self.gap_end - self.gap_start;
    }

    pub inline fn beforeGap(self: *const Buffer) []const u8 {
        return self.data[0..self.gap_start];
    }

    pub inline fn afterGap(self: *const Buffer) []const u8 {
        return self.data[self.gap_end..self.data.len];
    }

    pub inline fn byteAt(self: *const Buffer, idx: usize) u8 {
        if (idx < self.gap_start) {
            return self.data[idx];
        }
        return self.data[idx + (self.gap_end - self.gap_start)];
    }

    /// Zero-copy slice read starting at `byte_offset` (ideal for Tree-sitter TSInput).
    /// Returns the largest contiguous slice starting at `byte_offset`, or empty slice at EOF.
    pub inline fn sliceFrom(self: *const Buffer, byte_offset: usize) []const u8 {
        if (byte_offset < self.gap_start) {
            return self.data[byte_offset..self.gap_start];
        }
        const total = self.len();
        if (byte_offset >= total) return &.{};
        const after_off = byte_offset - self.gap_start;
        return self.data[self.gap_end + after_off .. self.data.len];
    }

    /// Copy logical range `[start..end]` into `dest` (dest.len must be >= end - start).
    pub fn copyRange(self: *const Buffer, start: usize, end: usize, dest: []u8) []u8 {
        const clamped_end = @min(end, self.len());
        const clamped_start = @min(start, clamped_end);
        const count = clamped_end - clamped_start;
        if (count == 0) return dest[0..0];

        if (clamped_end <= self.gap_start) {
            @memcpy(dest[0..count], self.data[clamped_start..clamped_end]);
        } else if (clamped_start >= self.gap_start) {
            const g = self.gapLen();
            @memcpy(dest[0..count], self.data[clamped_start + g .. clamped_end + g]);
        } else {
            const first_len = self.gap_start - clamped_start;
            const second_len = count - first_len;
            @memcpy(dest[0..first_len], self.data[clamped_start..self.gap_start]);
            @memcpy(dest[first_len..count], self.data[self.gap_end .. self.gap_end + second_len]);
        }
        return dest[0..count];
    }

    pub fn copyRangeAlloc(self: *const Buffer, allocator: Allocator, start: usize, end: usize) ![]u8 {
        const clamped_end = @min(end, self.len());
        const clamped_start = @min(start, clamped_end);
        const count = clamped_end - clamped_start;
        const out = try allocator.alloc(u8, count);
        _ = self.copyRange(clamped_start, clamped_end, out);
        return out;
    }

    pub fn toOwnedSlice(self: *const Buffer, allocator: Allocator) ![]u8 {
        return self.copyRangeAlloc(allocator, 0, self.len());
    }

    /// Returns a slice of the line bytes (excluding trailing '\n').
    /// If the line straddles the gap, copies into `scratch`; otherwise returns a zero-copy slice!
    pub fn lineSlice(self: *const Buffer, line: usize, scratch: *std.ArrayList(u8)) ![]const u8 {
        const start = self.lineStart(line);
        const end = self.lineEnd(line);
        if (start == end) return &.{};
        if (end <= self.gap_start) {
            return self.data[start..end];
        }
        if (start >= self.gap_start) {
            const g = self.gapLen();
            return self.data[start + g .. end + g];
        }
        const n = end - start;
        scratch.clearRetainingCapacity();
        try scratch.resize(self.allocator, n);
        return self.copyRange(start, end, scratch.items);
    }

    // -------------------------------------------------------------------------
    // Line Index Operations
    // -------------------------------------------------------------------------

    pub inline fn newlineCount(self: *const Buffer) usize {
        return self.nl_before.items.len + self.nl_after.items.len;
    }

    pub inline fn lineCount(self: *const Buffer) usize {
        return self.newlineCount() + 1;
    }

    /// Logical byte offset of the `i`-th `'\n'` (0-based). O(1).
    pub inline fn newlineOffset(self: *const Buffer, i: usize) usize {
        const nb = self.nl_before.items.len;
        if (i < nb) {
            return self.nl_before.items[i];
        }
        const after_idx = self.nl_after.items.len - 1 - (i - nb);
        return self.len() - self.nl_after.items[after_idx];
    }

    /// Byte offset of start of `line` (0-based). O(1).
    pub inline fn lineStart(self: *const Buffer, line: usize) usize {
        if (line == 0) return 0;
        const nls = self.newlineCount();
        if (line > nls) return self.len();
        return self.newlineOffset(line - 1) + 1;
    }

    /// Byte offset of end of `line` (pointing at `'\n'` or EOF). O(1).
    pub inline fn lineEnd(self: *const Buffer, line: usize) usize {
        const nls = self.newlineCount();
        if (line >= nls) return self.len();
        return self.newlineOffset(line);
    }

    /// Length in bytes of `line` (excluding `'\n'`). O(1).
    pub inline fn lineLen(self: *const Buffer, line: usize) usize {
        const s = self.lineStart(line);
        const e = self.lineEnd(line);
        return if (e >= s) e - s else 0;
    }

    /// Convert byte offset to 0-based line index. O(log(lines)).
    pub fn byteToLine(self: *const Buffer, offset: usize) usize {
        const total = self.len();
        const off = @min(offset, total);

        if (off <= self.gap_start) {
            // Count newlines strictly < off in ascending `nl_before`.
            const items = self.nl_before.items;
            var lo: usize = 0;
            var hi: usize = items.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (items[mid] < off) {
                    lo = mid + 1;
                } else {
                    hi = mid;
                }
            }
            return lo;
        } else {
            // `nl_before` are all < gap_start < off.
            // In `nl_after`, logical_offset = total - dist.
            // `nl_after` is sorted by *ascending* dist? Wait:
            // Earliest newline after gap has LARGEST dist (closest to gap_end),
            // and is stored at the TAIL of `nl_after`!
            // So `nl_after[0]` has SMALLEST dist (closest to EOF, largest logical offset),
            // and `nl_after[len-1]` has LARGEST dist (earliest logical offset after gap).
            // Thus as index goes 0..len-1, logical_offset = total - nl_after[i] DECREASES.
            // We want count of elements in `nl_after` with `total - dist < off`,
            // i.e. `dist > total - off`.
            const target_dist = total - off;
            const items = self.nl_after.items;
            // `items` is strictly ASCENDING in `dist` (items[0] smallest dist, items[len-1] largest dist).
            var lo: usize = 0;
            var hi: usize = items.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (items[mid] <= target_dist) {
                    lo = mid + 1;
                } else {
                    hi = mid;
                }
            }
            const after_before_off = items.len - lo;
            return self.nl_before.items.len + after_before_off;
        }
    }

    pub fn byteToPoint(self: *const Buffer, offset: usize) Point {
        const off = @min(offset, self.len());
        const row = self.byteToLine(off);
        const start = self.lineStart(row);
        return .{
            .row = @intCast(row),
            .col = @intCast(off - start),
        };
    }

    pub fn pointToByte(self: *const Buffer, point: Point) usize {
        const max_row = self.lineCount() - 1;
        const row = @min(@as(usize, point.row), max_row);
        const start = self.lineStart(row);
        const end = self.lineEnd(row);
        return @min(start + point.col, end);
    }

    /// Convert a byte column on `line` into its visual display column,
    /// expanding `\t` characters to `tab_width` tab stops and decoding UTF-8 codepoints.
    pub fn byteToDisplayCol(self: *const Buffer, line: usize, byte_col: usize) usize {
        const ls = self.lineStart(line);
        const le = self.lineEnd(line);
        const target = @min(ls + byte_col, le);
        var pos = ls;
        var vcol: usize = 0;
        while (pos < target) {
            const b = self.byteAt(pos);
            if (b == '\t') {
                vcol += nextTabStop(vcol);
                pos += 1;
            } else if (b < 0x80) {
                vcol += 1;
                pos += 1;
            } else {
                const seq_len: usize = std.unicode.utf8ByteSequenceLength(b) catch 1;
                vcol += 1;
                pos = @min(pos + seq_len, target);
            }
        }
        return vcol;
    }

    /// Convert a visual display column on `line` back to the corresponding byte offset in the buffer.
    pub fn displayColToByte(self: *const Buffer, line: usize, target_vcol: usize) usize {
        const ls = self.lineStart(line);
        const le = self.lineEnd(line);
        var pos = ls;
        var vcol: usize = 0;
        while (pos < le) {
            const b = self.byteAt(pos);
            const step_cols: usize = if (b == '\t') nextTabStop(vcol) else 1;
            if (vcol + step_cols > target_vcol) break;
            vcol += step_cols;
            if (b < 0x80) {
                pos += 1;
            } else {
                const seq_len: usize = std.unicode.utf8ByteSequenceLength(b) catch 1;
                pos = @min(pos + seq_len, le);
            }
        }
        return pos;
    }

    // -------------------------------------------------------------------------
    // Gap Movement & Reallocation
    // -------------------------------------------------------------------------

    fn ensureGap(self: *Buffer, needed: usize) !void {
        if (self.gapLen() >= needed) return;

        const current_len = self.len();
        const extra = @max(@max(needed, initial_gap), current_len / 2);
        const new_cap = current_len + extra;
        const new_data = try self.allocator.alloc(u8, new_cap);

        const after_len = self.data.len - self.gap_end;
        const new_gap_end = new_cap - after_len;

        @memcpy(new_data[0..self.gap_start], self.data[0..self.gap_start]);
        @memcpy(new_data[new_gap_end..new_cap], self.data[self.gap_end..self.data.len]);

        self.allocator.free(self.data);
        self.data = new_data;
        self.gap_end = new_gap_end;
        // Notice: `nl_before` offsets and `nl_after` distances-from-end are BOTH invariant!
    }

    pub fn moveGap(self: *Buffer, pos: usize) !void {
        const target = @min(pos, self.len());
        if (target == self.gap_start) return;

        const cap = self.data.len;
        const g = self.gapLen();

        if (target < self.gap_start) {
            const delta = self.gap_start - target;
            const new_gap_end = self.gap_end - delta;
            std.mem.copyBackwards(u8, self.data[new_gap_end..self.gap_end], self.data[target..self.gap_start]);

            // Shift newlines in [target .. gap_start) from nl_before -> nl_after.
            while (self.nl_before.items.len > 0) {
                const top = self.nl_before.items[self.nl_before.items.len - 1];
                if (top < target) break;
                _ = self.nl_before.pop();
                // New raw index after moving right by `g` is `top + g`.
                // Distance from end = cap - (top + g).
                try self.nl_after.append(self.allocator, cap - (top + g));
            }

            self.gap_start = target;
            self.gap_end = new_gap_end;
        } else {
            const delta = target - self.gap_start;
            const move_end_raw = self.gap_end + delta;
            std.mem.copyForwards(u8, self.data[self.gap_start..target], self.data[self.gap_end..move_end_raw]);

            // Shift newlines in [gap_end .. gap_end + delta) from nl_after -> nl_before.
            while (self.nl_after.items.len > 0) {
                const dist = self.nl_after.items[self.nl_after.items.len - 1];
                const raw_idx = cap - dist;
                if (raw_idx >= move_end_raw) break;
                _ = self.nl_after.pop();
                try self.nl_before.append(self.allocator, raw_idx - g);
            }

            self.gap_start = target;
            self.gap_end = move_end_raw;
        }
    }

    /// SIMD-accelerated newline scanner appending offsets (`base_offset + i`) to `nl_before`.
    fn indexNewlinesBefore(self: *Buffer, bytes: []const u8, base_offset: usize) !void {
        const VecLen = 32;
        const Vec = @Vector(VecLen, u8);
        const nl_vec: Vec = @splat('\n');

        var i: usize = 0;
        while (i + VecLen <= bytes.len) : (i += VecLen) {
            const chunk: Vec = bytes[i..][0..VecLen].*;
            const cmp = chunk == nl_vec;
            var mask: u32 = @bitCast(cmp);
            while (mask != 0) {
                const bit = @ctz(mask);
                try self.nl_before.append(self.allocator, base_offset + i + bit);
                mask &= mask - 1;
            }
        }
        while (i < bytes.len) : (i += 1) {
            if (bytes[i] == '\n') {
                try self.nl_before.append(self.allocator, base_offset + i);
            }
        }
    }

    // -------------------------------------------------------------------------
    // Core Editing Operations (with Undo & Tree-sitter EditEvent tracking)
    // -------------------------------------------------------------------------

    pub fn beginUndoGroup(self: *Buffer) void {
        self.undo_group +%= 1;
    }

    pub fn insert(self: *Buffer, pos: usize, bytes: []const u8, cursor_before: usize) !void {
        if (bytes.len == 0) return;
        const clamped = @min(pos, self.len());
        const start_pt = self.byteToPoint(clamped);

        try self.moveGap(clamped);
        try self.ensureGap(bytes.len);

        @memcpy(self.data[self.gap_start .. self.gap_start + bytes.len], bytes);
        try self.indexNewlinesBefore(bytes, self.gap_start);
        self.gap_start += bytes.len;

        const new_end_byte = clamped + bytes.len;
        const new_end_pt = self.byteToPoint(new_end_byte);

        try self.pending_edits.append(self.allocator, .{
            .start_byte = clamped,
            .old_end_byte = clamped,
            .new_end_byte = new_end_byte,
            .start_point = start_pt,
            .old_end_point = start_pt,
            .new_end_point = new_end_pt,
        });

        if (self.recording_undo) {
            self.clearUndoList(&self.redo_stack);
            const ins_copy = try self.allocator.dupe(u8, bytes);
            try self.undo_stack.append(self.allocator, .{
                .pos = clamped,
                .deleted = &.{},
                .inserted = ins_copy,
                .cursor_before = cursor_before,
                .cursor_after = new_end_byte,
                .group = self.undo_group,
            });
        }

        self.version += 1;
        self.dirty = true;
    }

    pub fn delete(self: *Buffer, pos: usize, count: usize, cursor_before: usize) !void {
        const total = self.len();
        if (count == 0 or pos >= total) return;
        const del_len = @min(count, total - pos);
        const end = pos + del_len;

        const start_pt = self.byteToPoint(pos);
        const old_end_pt = self.byteToPoint(end);

        const del_copy: []u8 = if (self.recording_undo)
            try self.copyRangeAlloc(self.allocator, pos, end)
        else
            &.{};

        // Move gap to `pos`, then advance `gap_end` by `del_len`!
        try self.moveGap(pos);
        const new_gap_end = self.gap_end + del_len;
        const cap = self.data.len;

        // Pop any newlines in [gap_end .. new_gap_end) from `nl_after`.
        while (self.nl_after.items.len > 0) {
            const dist = self.nl_after.items[self.nl_after.items.len - 1];
            const raw_idx = cap - dist;
            if (raw_idx >= new_gap_end) break;
            _ = self.nl_after.pop();
        }
        self.gap_end = new_gap_end;

        try self.pending_edits.append(self.allocator, .{
            .start_byte = pos,
            .old_end_byte = end,
            .new_end_byte = pos,
            .start_point = start_pt,
            .old_end_point = old_end_pt,
            .new_end_point = start_pt,
        });

        if (self.recording_undo) {
            self.clearUndoList(&self.redo_stack);
            try self.undo_stack.append(self.allocator, .{
                .pos = pos,
                .deleted = del_copy,
                .inserted = &.{},
                .cursor_before = cursor_before,
                .cursor_after = pos,
                .group = self.undo_group,
            });
        }

        self.version += 1;
        self.dirty = true;
    }

    pub fn undo(self: *Buffer) !?usize {
        if (self.undo_stack.items.len == 0) return null;
        const target_group = self.undo_stack.items[self.undo_stack.items.len - 1].group;
        var restore_cursor: usize = 0;

        self.recording_undo = false;
        defer self.recording_undo = true;

        while (self.undo_stack.items.len > 0) {
            const top = self.undo_stack.items[self.undo_stack.items.len - 1];
            if (top.group != target_group) break;
            const op = self.undo_stack.pop().?;

            if (op.inserted.len > 0) {
                try self.delete(op.pos, op.inserted.len, op.cursor_after);
            }
            if (op.deleted.len > 0) {
                try self.insert(op.pos, op.deleted, op.pos);
            }
            restore_cursor = op.cursor_before;
            try self.redo_stack.append(self.allocator, op);
        }
        return @min(restore_cursor, self.len());
    }

    pub fn redo(self: *Buffer) !?usize {
        if (self.redo_stack.items.len == 0) return null;
        const target_group = self.redo_stack.items[self.redo_stack.items.len - 1].group;
        var restore_cursor: usize = 0;

        self.recording_undo = false;
        defer self.recording_undo = true;

        while (self.redo_stack.items.len > 0) {
            const top = self.redo_stack.items[self.redo_stack.items.len - 1];
            if (top.group != target_group) break;
            const op = self.redo_stack.pop().?;

            if (op.deleted.len > 0) {
                try self.delete(op.pos, op.deleted.len, op.cursor_before);
            }
            if (op.inserted.len > 0) {
                try self.insert(op.pos, op.inserted, op.cursor_before);
            }
            restore_cursor = op.cursor_after;
            try self.undo_stack.append(self.allocator, op);
        }
        return @min(restore_cursor, self.len());
    }

    // -------------------------------------------------------------------------
    // UTF-8 Navigation Helpers
    // -------------------------------------------------------------------------

    pub fn nextCharOffset(self: *const Buffer, offset: usize) usize {
        const total = self.len();
        if (offset >= total) return total;
        const b = self.byteAt(offset);
        const step: usize = std.unicode.utf8ByteSequenceLength(b) catch 1;
        return @min(offset + step, total);
    }

    pub fn prevCharOffset(self: *const Buffer, offset: usize) usize {
        if (offset == 0) return 0;
        var pos = offset - 1;
        while (pos > 0 and (self.byteAt(pos) & 0xC0) == 0x80) {
            pos -= 1;
        }
        return pos;
    }

    pub fn charAt(self: *const Buffer, offset: usize) u21 {
        const total = self.len();
        if (offset >= total) return 0;
        const b0 = self.byteAt(offset);
        if (b0 < 0x80) return b0;
        const seq_len = std.unicode.utf8ByteSequenceLength(b0) catch return b0;
        if (offset + seq_len > total) return b0;
        var tmp: [4]u8 = undefined;
        for (0..seq_len) |i| tmp[i] = self.byteAt(offset + i);
        return std.unicode.utf8Decode(tmp[0..seq_len]) catch b0;
    }

    // -------------------------------------------------------------------------
    // Fast Substring Search (Forward & Backward, Case-Insensitive Option)
    // -------------------------------------------------------------------------

    pub fn findForward(self: *const Buffer, needle: []const u8, start_offset: usize, case_sensitive: bool) ?usize {
        if (needle.len == 0) return null;
        const total = self.len();
        if (needle.len > total) return null;

        const first_low = std.ascii.toLower(needle[0]);
        var pos = @min(start_offset, total);

        while (pos + needle.len <= total) : (pos += 1) {
            const b = self.byteAt(pos);
            const match_first = if (case_sensitive) b == needle[0] else std.ascii.toLower(b) == first_low;
            if (!match_first) continue;

            var ok = true;
            for (1..needle.len) |j| {
                const c = self.byteAt(pos + j);
                if (case_sensitive) {
                    if (c != needle[j]) {
                        ok = false;
                        break;
                    }
                } else {
                    if (std.ascii.toLower(c) != std.ascii.toLower(needle[j])) {
                        ok = false;
                        break;
                    }
                }
            }
            if (ok) return pos;
        }
        return null;
    }

    pub fn findBackward(self: *const Buffer, needle: []const u8, from_offset: usize, case_sensitive: bool) ?usize {
        if (needle.len == 0) return null;
        const total = self.len();
        if (needle.len > total) return null;

        const max_start = total - needle.len;
        if (from_offset == 0) return null;
        var pos = @min(from_offset - 1, max_start);
        const first_low = std.ascii.toLower(needle[0]);

        while (true) {
            const b = self.byteAt(pos);
            const match_first = if (case_sensitive) b == needle[0] else std.ascii.toLower(b) == first_low;
            if (match_first) {
                var ok = true;
                for (1..needle.len) |j| {
                    const c = self.byteAt(pos + j);
                    if (case_sensitive) {
                        if (c != needle[j]) {
                            ok = false;
                            break;
                        }
                    } else {
                        if (std.ascii.toLower(c) != std.ascii.toLower(needle[j])) {
                            ok = false;
                            break;
                        }
                    }
                }
                if (ok) return pos;
            }
            if (pos == 0) break;
            pos -= 1;
        }
        return null;
    }
};

// =============================================================================
// Unit Tests
// =============================================================================

test "Buffer gap operations and O(1) line index invariants" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.initFromSlice(alloc, "hello\nworld\nfoo\nbar");
    defer buf.deinit();

    try std.testing.expectEqual(@as(usize, 4), buf.lineCount());
    try std.testing.expectEqual(@as(usize, 0), buf.lineStart(0));
    try std.testing.expectEqual(@as(usize, 5), buf.lineEnd(0));
    try std.testing.expectEqual(@as(usize, 6), buf.lineStart(1));
    try std.testing.expectEqual(@as(usize, 11), buf.lineEnd(1));
    try std.testing.expectEqual(@as(usize, 12), buf.lineStart(2));
    try std.testing.expectEqual(@as(usize, 15), buf.lineEnd(2));
    try std.testing.expectEqual(@as(usize, 16), buf.lineStart(3));
    try std.testing.expectEqual(@as(usize, 19), buf.lineEnd(3));

    // Move gap to middle and insert text + newlines
    buf.beginUndoGroup();
    try buf.insert(6, "zig\nis fast\n", 6);
    try std.testing.expectEqual(@as(usize, 6), buf.lineCount());

    const flat = try buf.toOwnedSlice(alloc);
    defer alloc.free(flat);
    try std.testing.expectEqualStrings("hello\nzig\nis fast\nworld\nfoo\nbar", flat);

    // Check byteToPoint across both sides of the gap
    for (0..flat.len) |idx| {
        const pt = buf.byteToPoint(idx);
        try std.testing.expectEqual(idx, buf.pointToByte(pt));
    }

    // Delete across newlines
    buf.beginUndoGroup();
    try buf.delete(5, 13, 5); // deletes "\nzig\nis fast\n"
    const flat2 = try buf.toOwnedSlice(alloc);
    defer alloc.free(flat2);
    try std.testing.expectEqualStrings("helloworld\nfoo\nbar", flat2);
    try std.testing.expectEqual(@as(usize, 3), buf.lineCount());

    // Undo deletion
    _ = try buf.undo();
    const flat3 = try buf.toOwnedSlice(alloc);
    defer alloc.free(flat3);
    try std.testing.expectEqualStrings("hello\nzig\nis fast\nworld\nfoo\nbar", flat3);

    // Undo insertion
    _ = try buf.undo();
    const flat4 = try buf.toOwnedSlice(alloc);
    defer alloc.free(flat4);
    try std.testing.expectEqualStrings("hello\nworld\nfoo\nbar", flat4);

    // Redo insertion
    _ = try buf.redo();
    const flat5 = try buf.toOwnedSlice(alloc);
    defer alloc.free(flat5);
    try std.testing.expectEqualStrings("hello\nzig\nis fast\nworld\nfoo\nbar", flat5);
}

test "Buffer SIMD newline scan on large buffer" {
    const alloc = std.testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(alloc);
    for (0..2000) |i| {
        var line_buf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&line_buf, "line number {d} with some text\n", .{i}) catch unreachable;
        try src.appendSlice(alloc, line);
    }
    var buf = try Buffer.initFromSlice(alloc, src.items);
    defer buf.deinit();

    try std.testing.expectEqual(@as(usize, 2001), buf.lineCount());
    const pt = buf.byteToPoint(buf.lineStart(1234) + 5);
    try std.testing.expectEqual(@as(u32, 1234), pt.row);
    try std.testing.expectEqual(@as(u32, 5), pt.col);
}

test "Buffer byteToDisplayCol and displayColToByte handle tabs and tab stops" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.initFromSlice(alloc, "\tfmt.Println()\nab\tcd\n\t\tx");
    defer buf.deinit();

    // Line 0: "\tfmt.Println()" -> byte 0 = vcol 0, byte 1 ('f') = vcol 4, byte 4 ('.') = vcol 7
    try std.testing.expectEqual(@as(usize, 0), buf.byteToDisplayCol(0, 0));
    try std.testing.expectEqual(@as(usize, 4), buf.byteToDisplayCol(0, 1));
    try std.testing.expectEqual(@as(usize, 7), buf.byteToDisplayCol(0, 4));
    try std.testing.expectEqual(@as(usize, 1), buf.displayColToByte(0, 4) - buf.lineStart(0));

    // Line 1: "ab\tcd" -> 'a'=0, 'b'=1, '\t' expands 2 cols to stop 4, 'c'=4, 'd'=5
    try std.testing.expectEqual(@as(usize, 2), buf.byteToDisplayCol(1, 2));
    try std.testing.expectEqual(@as(usize, 4), buf.byteToDisplayCol(1, 3));
    try std.testing.expectEqual(@as(usize, 6), buf.byteToDisplayCol(1, 5));
    try std.testing.expectEqual(@as(usize, 3), buf.displayColToByte(1, 4) - buf.lineStart(1));

    // Line 2: "\t\tx" -> two tabs = vcol 8, 'x' = byte 2 -> vcol 8, after 'x' = vcol 9
    try std.testing.expectEqual(@as(usize, 8), buf.byteToDisplayCol(2, 2));
    try std.testing.expectEqual(@as(usize, 9), buf.byteToDisplayCol(2, 3));
}
