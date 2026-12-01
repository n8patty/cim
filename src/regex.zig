const std = @import("std");
const Allocator = std.mem.Allocator;
const Buffer = @import("buffer.zig").Buffer;

pub const MatchSpan = struct {
    start: usize,
    end: usize,
};

pub const CompileError = error{
    EmptyPattern,
    UnmatchedParen,
    UnclosedClass,
    InvalidQuantifier,
    InvalidEscape,
    PatternTooComplex,
    OutOfMemory,
};

/// 256-bit character class bitmap for O(1) single-instruction membership testing.
const CharClass = struct {
    bits: [4]u64 = .{ 0, 0, 0, 0 },

    inline fn set(self: *CharClass, b: u8) void {
        self.bits[b >> 6] |= (@as(u64, 1) << @intCast(b & 63));
    }

    inline fn setWithCase(self: *CharClass, b: u8, ignore_case: bool) void {
        self.set(b);
        if (ignore_case) {
            self.set(std.ascii.toLower(b));
            self.set(std.ascii.toUpper(b));
        }
    }

    inline fn contains(self: *const CharClass, b: u8) bool {
        return (self.bits[b >> 6] & (@as(u64, 1) << @intCast(b & 63))) != 0;
    }

    fn invert(self: *CharClass) void {
        for (&self.bits) |*w| w.* = ~w.*;
        // Never match newline in inverted classes during line-oriented search
        self.bits['\n' >> 6] &= ~(@as(u64, 1) << @intCast('\n' & 63));
    }

    fn addDigits(self: *CharClass) void {
        var c: u8 = '0';
        while (c <= '9') : (c += 1) self.set(c);
    }

    fn addWord(self: *CharClass) void {
        var c: u8 = '0';
        while (c <= '9') : (c += 1) self.set(c);
        c = 'A';
        while (c <= 'Z') : (c += 1) self.set(c);
        c = 'a';
        while (c <= 'z') : (c += 1) self.set(c);
        self.set('_');
    }

    fn addSpace(self: *CharClass) void {
        self.set(' ');
        self.set('\t');
        self.set('\r');
        self.set(0x0b);
        self.set(0x0c);
    }
};

const Inst = union(enum) {
    char: u8,
    any,
    class: u16,
    anchor_bol,
    anchor_eol,
    anchor_word_bound,
    anchor_word_start,
    anchor_word_end,
    split: struct { x: u32, y: u32 },
    jmp: u32,
    match,
};

const PatchList = std.ArrayList(u32);

const Frag = struct {
    start: u32,
    outs: PatchList,
};

/// Linear-time Thompson NFA Regex Engine supporting Neovim/standard regex syntax:
/// `.`, `^`, `$`, `\<`, `\>`, `\b`, `[abc]`, `[^a-z]`, `\d`/`\D`, `\w`/`\W`,
/// `\s`/`\S`, `*`, `+`, `?`, `{n,m}`, `*?`, `+?`, `??`, `(...)`, `(?:...)`, `|`,
/// plus Neovim flags `\c` (ignorecase), `\C` (matchcase), `\v` (very magic),
/// `\V` (very nomagic / literal), and smart-case by default.
pub const Regex = struct {
    allocator: Allocator,
    code: []Inst,
    classes: []CharClass,
    start_pc: u32,
    ignore_case: bool,

    // Reusable VM scratch state for zero-alloc per-line matching
    curr: []Thread,
    next: []Thread,
    seen: []u32,
    gen: u32 = 1,

    const Thread = struct {
        pc: u32,
        start: usize,
    };

    const max_insts: usize = 4096;

    pub fn compile(allocator: Allocator, raw_pattern: []const u8) CompileError!Regex {
        if (raw_pattern.len == 0) return error.EmptyPattern;

        // Preprocess Neovim inline flags: \c, \C, \v, \V
        var force_case: ?bool = null; // true = ignore_case, false = case_sensitive
        var very_nomagic = false;
        var cleaned: std.ArrayList(u8) = .empty;
        defer cleaned.deinit(allocator);

        var idx: usize = 0;
        while (idx < raw_pattern.len) {
            if (raw_pattern[idx] == '\\' and idx + 1 < raw_pattern.len) {
                const nxt = raw_pattern[idx + 1];
                if (nxt == 'c') {
                    force_case = true;
                    idx += 2;
                    continue;
                } else if (nxt == 'C') {
                    force_case = false;
                    idx += 2;
                    continue;
                } else if (nxt == 'v') {
                    very_nomagic = false;
                    idx += 2;
                    continue;
                } else if (nxt == 'V') {
                    very_nomagic = true;
                    idx += 2;
                    continue;
                }
            }
            if (very_nomagic) {
                const ch = raw_pattern[idx];
                if (isMetaChar(ch)) {
                    try cleaned.append(allocator, '\\');
                }
                try cleaned.append(allocator, ch);
                idx += 1;
            } else {
                try cleaned.append(allocator, raw_pattern[idx]);
                idx += 1;
            }
        }

        if (cleaned.items.len == 0) return error.EmptyPattern;

        // Smart-case: case-insensitive unless pattern contains an uppercase ASCII letter
        const ignore_case = if (force_case) |fc| fc else blk: {
            var has_upper = false;
            var j: usize = 0;
            while (j < cleaned.items.len) : (j += 1) {
                if (cleaned.items[j] == '\\' and j + 1 < cleaned.items.len) {
                    // Don't treat \D, \W, \S, \B as uppercase triggering smart-case
                    j += 1;
                    continue;
                }
                if (std.ascii.isUpper(cleaned.items[j])) {
                    has_upper = true;
                    break;
                }
            }
            break :blk !has_upper;
        };

        var compiler = Compiler{
            .allocator = allocator,
            .src = cleaned.items,
            .pos = 0,
            .ignore_case = ignore_case,
            .insts = .empty,
            .classes = .empty,
        };
        errdefer {
            compiler.insts.deinit(allocator);
            compiler.classes.deinit(allocator);
        }

        var root = try compiler.parseAlt();
        defer root.outs.deinit(allocator);
        if (compiler.pos != compiler.src.len) {
            return error.UnmatchedParen;
        }
        const match_pc = try compiler.emit(.match);
        compiler.patch(&root.outs, match_pc);

        const code = try compiler.insts.toOwnedSlice(allocator);
        errdefer allocator.free(code);
        const classes = try compiler.classes.toOwnedSlice(allocator);
        errdefer allocator.free(classes);

        const curr = try allocator.alloc(Thread, code.len);
        errdefer allocator.free(curr);
        const next = try allocator.alloc(Thread, code.len);
        errdefer allocator.free(next);
        const seen = try allocator.alloc(u32, code.len);
        @memset(seen, 0);

        return .{
            .allocator = allocator,
            .code = code,
            .classes = classes,
            .start_pc = root.start,
            .ignore_case = ignore_case,
            .curr = curr,
            .next = next,
            .seen = seen,
            .gen = 1,
        };
    }

    pub fn deinit(self: *Regex) void {
        self.allocator.free(self.code);
        self.allocator.free(self.classes);
        self.allocator.free(self.curr);
        self.allocator.free(self.next);
        self.allocator.free(self.seen);
    }

    /// Find the leftmost match in `line` starting at or after `from_col`.
    /// Runs in guaranteed O(line.len * code.len) time with zero allocations.
    pub fn findInLine(self: *Regex, line: []const u8, from_col: usize) ?MatchSpan {
        if (from_col > line.len) return null;

        var curr_len: usize = 0;
        var best: ?MatchSpan = null;

        var pos = from_col;
        while (pos <= line.len) : (pos += 1) {
            // Only spawn new candidate start threads if we haven't found a match yet
            if (best == null) {
                self.bumpGen();
                // Re-stamp existing active threads so they take priority over later start positions
                for (self.curr[0..curr_len]) |t| {
                    self.seen[t.pc] = self.gen;
                }
                self.addThread(self.curr, &curr_len, self.start_pc, pos, line, pos);
            }

            if (curr_len == 0) break;

            var next_len: usize = 0;
            self.bumpGen();

            const ch_opt: ?u8 = if (pos < line.len) line[pos] else null;
            for (self.curr[0..curr_len]) |t| {
                // Prune threads that started strictly later than an already-found match
                if (best) |b| {
                    if (t.start > b.start) continue;
                }

                switch (self.code[t.pc]) {
                    .match => {
                        if (best == null or t.start < best.?.start or (t.start == best.?.start and pos > best.?.end)) {
                            best = .{ .start = t.start, .end = pos };
                        }
                        // Because threads are ordered by priority, stop lower-priority branches of same/later start
                        break;
                    },
                    .char => |expected| {
                        if (ch_opt) |ch| {
                            const ok = if (self.ignore_case)
                                std.ascii.toLower(ch) == expected
                            else
                                ch == expected;
                            if (ok) {
                                self.addThread(self.next, &next_len, t.pc + 1, t.start, line, pos + 1);
                            }
                        }
                    },
                    .any => {
                        if (ch_opt) |ch| {
                            if (ch != '\n') {
                                self.addThread(self.next, &next_len, t.pc + 1, t.start, line, pos + 1);
                            }
                        }
                    },
                    .class => |cls_idx| {
                        if (ch_opt) |ch| {
                            if (self.classes[cls_idx].contains(ch)) {
                                self.addThread(self.next, &next_len, t.pc + 1, t.start, line, pos + 1);
                            }
                        }
                    },
                    else => {},
                }
            }

            const tmp = self.curr;
            self.curr = self.next;
            self.next = tmp;
            curr_len = next_len;

            if (best != null and curr_len == 0) break;
        }
        return best;
    }

    /// Find the last match in `line` whose `start < limit_col`.
    pub fn findLastInLineBefore(self: *Regex, line: []const u8, limit_col: usize) ?MatchSpan {
        var last: ?MatchSpan = null;
        var col: usize = 0;
        while (col < limit_col and col <= line.len) {
            const m = self.findInLine(line, col) orelse break;
            if (m.start >= limit_col) break;
            last = m;
            col = if (m.end > m.start) m.start + 1 else m.start + 1;
        }
        return last;
    }

    /// Collect all non-overlapping matches in `line` (for `hlsearch` viewport highlighting).
    pub fn findAllInLine(self: *Regex, allocator: Allocator, line: []const u8, out: *std.ArrayList(MatchSpan)) !void {
        out.clearRetainingCapacity();
        var col: usize = 0;
        while (col <= line.len) {
            const m = self.findInLine(line, col) orelse break;
            if (m.end > m.start) {
                try out.append(allocator, m);
                col = m.end;
            } else {
                col = m.start + 1;
            }
            if (out.items.len >= 256) break;
        }
    }

    /// Search forward across `buf` starting at `start_offset` (wrapping around EOF -> BOF).
    pub fn findForwardInBuffer(self: *Regex, buf: *const Buffer, start_offset: usize, scratch: *std.ArrayList(u8)) !?MatchSpan {
        const total_lines = buf.lineCount();
        if (total_lines == 0) return null;

        const clamped = @min(start_offset, buf.len());
        const start_line = buf.byteToLine(clamped);
        const start_col = clamped - buf.lineStart(start_line);

        // 1. From start_line to end of file
        var line_idx = start_line;
        while (line_idx < total_lines) : (line_idx += 1) {
            const line_bytes = try buf.lineSlice(line_idx, scratch);
            const col_from = if (line_idx == start_line) start_col else 0;
            if (self.findInLine(line_bytes, col_from)) |m| {
                const ls = buf.lineStart(line_idx);
                return .{ .start = ls + m.start, .end = ls + m.end };
            }
        }
        // 2. Wrap around: 0 .. start_line (inclusive, before start_col)
        line_idx = 0;
        while (line_idx <= start_line) : (line_idx += 1) {
            const line_bytes = try buf.lineSlice(line_idx, scratch);
            if (self.findInLine(line_bytes, 0)) |m| {
                if (line_idx == start_line and m.start >= start_col) break;
                const ls = buf.lineStart(line_idx);
                return .{ .start = ls + m.start, .end = ls + m.end };
            }
        }
        return null;
    }

    /// Search backward across `buf` strictly before `from_offset` (wrapping around BOF -> EOF).
    pub fn findBackwardInBuffer(self: *Regex, buf: *const Buffer, from_offset: usize, scratch: *std.ArrayList(u8)) !?MatchSpan {
        const total_lines = buf.lineCount();
        if (total_lines == 0) return null;

        const clamped = @min(from_offset, buf.len());
        const start_line = buf.byteToLine(clamped);
        const start_col = clamped - buf.lineStart(start_line);

        // 1. From start_line down to 0
        var line_idx: isize = @intCast(start_line);
        while (line_idx >= 0) : (line_idx -= 1) {
            const li: usize = @intCast(line_idx);
            const line_bytes = try buf.lineSlice(li, scratch);
            const limit = if (li == start_line) start_col else line_bytes.len + 1;
            if (self.findLastInLineBefore(line_bytes, limit)) |m| {
                const ls = buf.lineStart(li);
                return .{ .start = ls + m.start, .end = ls + m.end };
            }
        }
        // 2. Wrap around: total_lines - 1 down to start_line
        line_idx = @intCast(total_lines - 1);
        while (line_idx >= @as(isize, @intCast(start_line))) : (line_idx -= 1) {
            const li: usize = @intCast(line_idx);
            const line_bytes = try buf.lineSlice(li, scratch);
            if (self.findLastInLineBefore(line_bytes, line_bytes.len + 1)) |m| {
                const ls = buf.lineStart(li);
                return .{ .start = ls + m.start, .end = ls + m.end };
            }
        }
        return null;
    }

    inline fn bumpGen(self: *Regex) void {
        self.gen +%= 1;
        if (self.gen == 0) {
            @memset(self.seen, 0);
            self.gen = 1;
        }
    }

    fn addThread(self: *Regex, list: []Thread, len: *usize, pc: u32, start: usize, line: []const u8, pos: usize) void {
        if (pc >= self.code.len) return;
        if (self.seen[pc] == self.gen) return;
        self.seen[pc] = self.gen;

        switch (self.code[pc]) {
            .jmp => |target| self.addThread(list, len, target, start, line, pos),
            .split => |sp| {
                self.addThread(list, len, sp.x, start, line, pos);
                self.addThread(list, len, sp.y, start, line, pos);
            },
            .anchor_bol => {
                if (pos == 0) self.addThread(list, len, pc + 1, start, line, pos);
            },
            .anchor_eol => {
                if (pos == line.len) self.addThread(list, len, pc + 1, start, line, pos);
            },
            .anchor_word_bound => {
                const prev_w = pos > 0 and isWordByte(line[pos - 1]);
                const curr_w = pos < line.len and isWordByte(line[pos]);
                if (prev_w != curr_w) self.addThread(list, len, pc + 1, start, line, pos);
            },
            .anchor_word_start => {
                const prev_w = pos > 0 and isWordByte(line[pos - 1]);
                const curr_w = pos < line.len and isWordByte(line[pos]);
                if (!prev_w and curr_w) self.addThread(list, len, pc + 1, start, line, pos);
            },
            .anchor_word_end => {
                const prev_w = pos > 0 and isWordByte(line[pos - 1]);
                const curr_w = pos < line.len and isWordByte(line[pos]);
                if (prev_w and !curr_w) self.addThread(list, len, pc + 1, start, line, pos);
            },
            else => {
                if (len.* < list.len) {
                    list[len.*] = .{ .pc = pc, .start = start };
                    len.* += 1;
                }
            },
        }
    }
};

inline fn isWordByte(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_';
}

inline fn isMetaChar(c: u8) bool {
    return switch (c) {
        '.', '^', '$', '*', '+', '?', '(', ')', '[', ']', '{', '}', '|', '\\' => true,
        else => false,
    };
}

/// Escape literal text into a regex pattern (used for `*` / `#` word search).
pub fn escapeWordRegex(allocator: Allocator, word: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "\\<");
    for (word) |c| {
        if (isMetaChar(c)) try out.append(allocator, '\\');
        try out.append(allocator, c);
    }
    try out.appendSlice(allocator, "\\>");
    return out.toOwnedSlice(allocator);
}

// =============================================================================
// Vim/Neovim `:s` / `:%s` / `:'<,'>s` / `:N,Ms` Substitution Parser
// =============================================================================

pub const LineRange = struct {
    start_line: usize, // 0-based inclusive
    end_line: usize, // 0-based inclusive
};

pub const SubFlags = struct {
    global: bool = false, // g: all matches per line
    confirm: bool = false, // c: interactive confirm (y/n/a/q/l)
    ignore_case: bool = false, // i: force case-insensitive
    case_sensitive: bool = false, // I: force case-sensitive
    count_only: bool = false, // n: report match count without modifying
};

pub const SubstituteSpec = struct {
    range: LineRange,
    pattern: []u8,
    replacement: []u8,
    flags: SubFlags,

    pub fn deinit(self: *SubstituteSpec, allocator: Allocator) void {
        allocator.free(self.pattern);
        allocator.free(self.replacement);
    }
};

/// Parse a Vim/Neovim Ex substitution command:
///   `[range]s[ubstitute]<delim><pattern>[<delim><replacement>[<delim>[flags]]]`
/// Returns `null` if `raw` is not a substitute command.
pub fn parseSubstitute(
    allocator: Allocator,
    raw: []const u8,
    cur_line: usize,
    total_lines: usize,
    vis_range: ?LineRange,
) !?SubstituteSpec {
    const s = std.mem.trim(u8, raw, " \t");
    if (s.len < 2) return null;

    const max_line = if (total_lines > 0) total_lines - 1 else 0;
    var pos: usize = 0;
    var range = LineRange{ .start_line = cur_line, .end_line = cur_line };

    // 1. Parse optional range prefix: `%`, `'<,'>`, or `<addr>[,<addr>]`
    if (s[pos] == '%') {
        range = .{ .start_line = 0, .end_line = max_line };
        pos += 1;
    } else if (std.mem.startsWith(u8, s[pos..], "'<,'>")) {
        if (vis_range) |vr| {
            range = .{
                .start_line = @min(vr.start_line, max_line),
                .end_line = @min(vr.end_line, max_line),
            };
        }
        pos += 5;
    } else if (parseLineAddr(s, &pos, cur_line, max_line)) |addr1| {
        range.start_line = addr1;
        range.end_line = addr1;
        if (pos < s.len and s[pos] == ',') {
            pos += 1;
            if (parseLineAddr(s, &pos, cur_line, max_line)) |addr2| {
                range.end_line = addr2;
            } else {
                return null;
            }
        }
        if (range.start_line > range.end_line) {
            const tmp = range.start_line;
            range.start_line = range.end_line;
            range.end_line = tmp;
        }
    }

    // Skip optional spaces between range and `s`
    while (pos < s.len and (s[pos] == ' ' or s[pos] == '\t')) : (pos += 1) {}

    // 2. Match `substitute` or `s` followed by a non-alphanumeric delimiter
    if (pos >= s.len or s[pos] != 's') return null;
    if (std.mem.startsWith(u8, s[pos..], "substitute") and pos + 10 < s.len and !std.ascii.isAlphanumeric(s[pos + 10])) {
        pos += 10;
    } else if (pos + 1 < s.len and !std.ascii.isAlphanumeric(s[pos + 1]) and s[pos + 1] != ' ' and s[pos + 1] != '\t') {
        pos += 1;
    } else {
        return null;
    }

    if (pos >= s.len) return null;
    const delim = s[pos];
    pos += 1;

    // 3. Parse pattern up to unescaped `delim`
    var pat: std.ArrayList(u8) = .empty;
    errdefer pat.deinit(allocator);
    while (pos < s.len) {
        if (s[pos] == '\\' and pos + 1 < s.len) {
            if (s[pos + 1] == delim) {
                try pat.append(allocator, delim);
                pos += 2;
                continue;
            }
            try pat.append(allocator, '\\');
            try pat.append(allocator, s[pos + 1]);
            pos += 2;
            continue;
        }
        if (s[pos] == delim) {
            pos += 1;
            break;
        }
        try pat.append(allocator, s[pos]);
        pos += 1;
    }

    // 4. Parse replacement up to unescaped `delim` (or end of string — trailing delim optional!)
    var repl: std.ArrayList(u8) = .empty;
    errdefer repl.deinit(allocator);
    var saw_closing_delim = false;
    while (pos < s.len) {
        if (s[pos] == '\\' and pos + 1 < s.len) {
            if (s[pos + 1] == delim) {
                try repl.append(allocator, delim);
                pos += 2;
                continue;
            }
            try repl.append(allocator, '\\');
            try repl.append(allocator, s[pos + 1]);
            pos += 2;
            continue;
        }
        if (s[pos] == delim) {
            pos += 1;
            saw_closing_delim = true;
            break;
        }
        try repl.append(allocator, s[pos]);
        pos += 1;
    }

    // 5. Parse flags (`g`, `c`, `i`, `I`, `n`) if closing delimiter was present
    var flags = SubFlags{};
    if (saw_closing_delim) {
        while (pos < s.len) : (pos += 1) {
            switch (s[pos]) {
                'g' => flags.global = true,
                'c' => flags.confirm = true,
                'i' => {
                    flags.ignore_case = true;
                    flags.case_sensitive = false;
                },
                'I' => {
                    flags.case_sensitive = true;
                    flags.ignore_case = false;
                },
                'n' => flags.count_only = true,
                ' ', '\t' => {},
                else => {},
            }
        }
    }

    return .{
        .range = range,
        .pattern = try pat.toOwnedSlice(allocator),
        .replacement = try repl.toOwnedSlice(allocator),
        .flags = flags,
    };
}

fn parseLineAddr(s: []const u8, pos: *usize, cur_line: usize, max_line: usize) ?usize {
    if (pos.* >= s.len) return null;
    if (s[pos.*] == '.') {
        pos.* += 1;
        return cur_line;
    }
    if (s[pos.*] == '$') {
        pos.* += 1;
        return max_line;
    }
    if (std.ascii.isDigit(s[pos.*])) {
        var val: usize = 0;
        while (pos.* < s.len and std.ascii.isDigit(s[pos.*])) : (pos.* += 1) {
            val = val * 10 + (s[pos.*] - '0');
        }
        if (val == 0) return 0;
        return @min(val - 1, max_line);
    }
    return null;
}

/// Expand Vim replacement string escapes (`&` / `\0` -> matched text, `\t`, `\r`, `\n`, `\\`, `\&`).
pub fn expandReplacement(allocator: Allocator, repl: []const u8, matched: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < repl.len) {
        if (repl[i] == '&') {
            try out.appendSlice(allocator, matched);
            i += 1;
        } else if (repl[i] == '\\' and i + 1 < repl.len) {
            const nxt = repl[i + 1];
            switch (nxt) {
                '0' => try out.appendSlice(allocator, matched),
                '&' => try out.append(allocator, '&'),
                't' => try out.append(allocator, '\t'),
                'r', 'n' => try out.append(allocator, '\n'),
                '\\' => try out.append(allocator, '\\'),
                else => try out.append(allocator, nxt),
            }
            i += 2;
        } else {
            try out.append(allocator, repl[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

// =============================================================================
// Recursive-Descent Regex Compiler -> Thompson NFA Bytecode
// =============================================================================

const Compiler = struct {
    allocator: Allocator,
    src: []const u8,
    pos: usize,
    ignore_case: bool,
    insts: std.ArrayList(Inst),
    classes: std.ArrayList(CharClass),

    fn emit(self: *Compiler, inst: Inst) CompileError!u32 {
        if (self.insts.items.len >= Regex.max_insts) return error.PatternTooComplex;
        const pc: u32 = @intCast(self.insts.items.len);
        try self.insts.append(self.allocator, inst);
        return pc;
    }

    fn addClass(self: *Compiler, cls: CharClass) CompileError!u16 {
        const id: u16 = @intCast(self.classes.items.len);
        try self.classes.append(self.allocator, cls);
        return id;
    }

    fn patch(self: *Compiler, outs: *const PatchList, target: u32) void {
        for (outs.items) |slot| {
            // High bit encodes split.y; low bits encode inst index
            const is_split_y = (slot & 0x8000_0000) != 0;
            const pc = slot & 0x7FFF_FFFF;
            switch (self.insts.items[pc]) {
                .jmp => |*j| j.* = target,
                .split => |*sp| {
                    if (is_split_y) sp.y = target else sp.x = target;
                },
                else => {},
            }
        }
    }

    fn parseAlt(self: *Compiler) CompileError!Frag {
        var left = try self.parseConcat();
        errdefer left.outs.deinit(self.allocator);

        while (self.pos < self.src.len) {
            if (self.src[self.pos] == '|') {
                self.pos += 1;
            } else {
                break;
            }

            var right = try self.parseConcat();
            errdefer right.outs.deinit(self.allocator);

            const sp = try self.emit(.{ .split = .{ .x = left.start, .y = right.start } });
            try left.outs.appendSlice(self.allocator, right.outs.items);
            right.outs.deinit(self.allocator);
            left.start = sp;
        }
        return left;
    }

    fn parseConcat(self: *Compiler) CompileError!Frag {
        var result: ?Frag = null;
        errdefer if (result) |*r| r.outs.deinit(self.allocator);

        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == '|' or c == ')') break;

            var item = try self.parseQuantified();
            errdefer item.outs.deinit(self.allocator);

            if (result) |*res| {
                self.patch(&res.outs, item.start);
                res.outs.deinit(self.allocator);
                res.outs = item.outs;
            } else {
                result = item;
            }
        }

        if (result) |r| return r;
        // Empty branch (e.g. `(foo|)`) -> epsilon nop jump
        const j = try self.emit(.{ .jmp = 0 });
        var outs: PatchList = .empty;
        try outs.append(self.allocator, j);
        return .{ .start = j, .outs = outs };
    }

    fn parseQuantified(self: *Compiler) CompileError!Frag {
        const atom_start_pos = self.pos;
        var frag = try self.parseAtom();
        errdefer frag.outs.deinit(self.allocator);

        if (self.pos >= self.src.len) return frag;

        const q = self.src[self.pos];
        if (q == '*' or q == '+' or q == '?') {
            self.pos += 1;
            const non_greedy = (self.pos < self.src.len and self.src[self.pos] == '?');
            if (non_greedy) self.pos += 1;
            return try self.applySimpleQuantifier(frag, q, non_greedy);
        }

        // Bounded repetition `{n}`, `{n,}`, `{n,m}`
        if (q == '{') {
            if (self.parseBraces()) |bounds| {
                const atom_end_pos = self.pos;
                // Re-compile atom cleanly `min` times + `(max - min)` optional copies (or `*` if unbounded)
                frag.outs.deinit(self.allocator);
                // Rewind insts? Easier: emit from `atom_start_pos` using a saved slice length:
                const save_pos = atom_end_pos;
                const atom_src = self.src[atom_start_pos..bounds.brace_start];

                // Build `min` required + optional/star repeats by compiling sub-compiler slices
                var combined: ?Frag = null;
                errdefer if (combined) |*cm| cm.outs.deinit(self.allocator);

                for (0..bounds.min) |_| {
                    const rep = try self.compileAtomSlice(atom_src);
                    if (combined) |*cm| {
                        self.patch(&cm.outs, rep.start);
                        cm.outs.deinit(self.allocator);
                        cm.outs = rep.outs;
                    } else {
                        combined = rep;
                    }
                }

                if (bounds.max) |max_n| {
                    if (max_n < bounds.min) return error.InvalidQuantifier;
                    const opt_count = @min(max_n - bounds.min, 32);
                    for (0..opt_count) |_| {
                        const rep = try self.compileAtomSlice(atom_src);
                        const opt_frag = try self.applySimpleQuantifier(rep, '?', false);
                        if (combined) |*cm| {
                            self.patch(&cm.outs, opt_frag.start);
                            cm.outs.deinit(self.allocator);
                            cm.outs = opt_frag.outs;
                        } else {
                            combined = opt_frag;
                        }
                    }
                } else {
                    const rep = try self.compileAtomSlice(atom_src);
                    const star_frag = try self.applySimpleQuantifier(rep, '*', false);
                    if (combined) |*cm| {
                        self.patch(&cm.outs, star_frag.start);
                        cm.outs.deinit(self.allocator);
                        cm.outs = star_frag.outs;
                    } else {
                        combined = star_frag;
                    }
                }

                self.pos = save_pos;
                if (combined) |cm| return cm;
                const j = try self.emit(.{ .jmp = 0 });
                var outs: PatchList = .empty;
                try outs.append(self.allocator, j);
                return .{ .start = j, .outs = outs };
            }
        }

        return frag;
    }

    fn compileAtomSlice(self: *Compiler, slice: []const u8) CompileError!Frag {
        const orig_src = self.src;
        const orig_pos = self.pos;
        defer {
            self.src = orig_src;
            self.pos = orig_pos;
        }
        self.src = slice;
        self.pos = 0;
        return try self.parseAtom();
    }

    const BraceBounds = struct {
        min: usize,
        max: ?usize,
        brace_start: usize,
    };

    fn parseBraces(self: *Compiler) ?BraceBounds {
        const start = self.pos;
        var p = start + 1;
        var min_val: usize = 0;
        var has_min = false;
        while (p < self.src.len and std.ascii.isDigit(self.src[p])) : (p += 1) {
            min_val = min_val * 10 + (self.src[p] - '0');
            has_min = true;
            if (min_val > 64) return null;
        }
        if (!has_min or p >= self.src.len) return null;
        if (self.src[p] == '}') {
            self.pos = p + 1;
            return .{ .min = min_val, .max = min_val, .brace_start = start };
        }
        if (self.src[p] != ',') return null;
        p += 1;
        if (p < self.src.len and self.src[p] == '}') {
            self.pos = p + 1;
            return .{ .min = min_val, .max = null, .brace_start = start };
        }
        var max_val: usize = 0;
        var has_max = false;
        while (p < self.src.len and std.ascii.isDigit(self.src[p])) : (p += 1) {
            max_val = max_val * 10 + (self.src[p] - '0');
            has_max = true;
            if (max_val > 64) return null;
        }
        if (!has_max or p >= self.src.len or self.src[p] != '}') return null;
        self.pos = p + 1;
        return .{ .min = min_val, .max = max_val, .brace_start = start };
    }

    fn applySimpleQuantifier(self: *Compiler, frag_in: Frag, q: u8, non_greedy: bool) CompileError!Frag {
        var frag = frag_in;
        switch (q) {
            '?' => {
                const sp = try self.emit(if (non_greedy)
                    .{ .split = .{ .x = 0, .y = frag.start } }
                else
                    .{ .split = .{ .x = frag.start, .y = 0 } });
                const out_slot = if (non_greedy) sp else (sp | 0x8000_0000);
                try frag.outs.append(self.allocator, out_slot);
                return .{ .start = sp, .outs = frag.outs };
            },
            '*' => {
                const sp = try self.emit(if (non_greedy)
                    .{ .split = .{ .x = 0, .y = frag.start } }
                else
                    .{ .split = .{ .x = frag.start, .y = 0 } });
                self.patch(&frag.outs, sp);
                frag.outs.clearRetainingCapacity();
                const out_slot = if (non_greedy) sp else (sp | 0x8000_0000);
                try frag.outs.append(self.allocator, out_slot);
                return .{ .start = sp, .outs = frag.outs };
            },
            '+' => {
                const sp = try self.emit(if (non_greedy)
                    .{ .split = .{ .x = 0, .y = frag.start } }
                else
                    .{ .split = .{ .x = frag.start, .y = 0 } });
                self.patch(&frag.outs, sp);
                frag.outs.clearRetainingCapacity();
                const out_slot = if (non_greedy) sp else (sp | 0x8000_0000);
                try frag.outs.append(self.allocator, out_slot);
                return .{ .start = frag.start, .outs = frag.outs };
            },
            else => return frag,
        }
    }

    fn parseAtom(self: *Compiler) CompileError!Frag {
        const c = self.src[self.pos];
        switch (c) {
            '(' => {
                self.pos += 1;
                // Optional non-capturing `(?:...)`
                if (self.pos + 1 < self.src.len and self.src[self.pos] == '?' and self.src[self.pos + 1] == ':') {
                    self.pos += 2;
                }
                const inner = try self.parseAlt();
                if (self.pos >= self.src.len or self.src[self.pos] != ')') {
                    var tmp = inner.outs;
                    tmp.deinit(self.allocator);
                    return error.UnmatchedParen;
                }
                self.pos += 1;
                return inner;
            },
            '[' => return try self.parseCharClass(),
            '.' => {
                self.pos += 1;
                return try self.emitSingle(.any);
            },
            '^' => {
                self.pos += 1;
                return try self.emitSingle(.anchor_bol);
            },
            '$' => {
                self.pos += 1;
                return try self.emitSingle(.anchor_eol);
            },
            '*', '+', '?' => return error.InvalidQuantifier,
            '\\' => {
                self.pos += 1;
                if (self.pos >= self.src.len) return error.InvalidEscape;
                const esc = self.src[self.pos];
                self.pos += 1;
                switch (esc) {
                    'b' => return try self.emitSingle(.anchor_word_bound),
                    '<' => return try self.emitSingle(.anchor_word_start),
                    '>' => return try self.emitSingle(.anchor_word_end),
                    'd' => {
                        var cls = CharClass{};
                        cls.addDigits();
                        return try self.emitSingle(.{ .class = try self.addClass(cls) });
                    },
                    'D' => {
                        var cls = CharClass{};
                        cls.addDigits();
                        cls.invert();
                        return try self.emitSingle(.{ .class = try self.addClass(cls) });
                    },
                    'w' => {
                        var cls = CharClass{};
                        cls.addWord();
                        return try self.emitSingle(.{ .class = try self.addClass(cls) });
                    },
                    'W' => {
                        var cls = CharClass{};
                        cls.addWord();
                        cls.invert();
                        return try self.emitSingle(.{ .class = try self.addClass(cls) });
                    },
                    's' => {
                        var cls = CharClass{};
                        cls.addSpace();
                        return try self.emitSingle(.{ .class = try self.addClass(cls) });
                    },
                    'S' => {
                        var cls = CharClass{};
                        cls.addSpace();
                        cls.invert();
                        return try self.emitSingle(.{ .class = try self.addClass(cls) });
                    },
                    't' => return try self.emitSingle(.{ .char = '\t' }),
                    'r' => return try self.emitSingle(.{ .char = '\r' }),
                    'n' => return try self.emitSingle(.{ .char = '\n' }),
                    else => {
                        const lit = if (self.ignore_case) std.ascii.toLower(esc) else esc;
                        return try self.emitSingle(.{ .char = lit });
                    },
                }
            },
            else => {
                self.pos += 1;
                const lit = if (self.ignore_case) std.ascii.toLower(c) else c;
                return try self.emitSingle(.{ .char = lit });
            },
        }
    }

    fn parseCharClass(self: *Compiler) CompileError!Frag {
        self.pos += 1; // skip '['
        var negated = false;
        if (self.pos < self.src.len and self.src[self.pos] == '^') {
            negated = true;
            self.pos += 1;
        }
        var cls = CharClass{};
        var first = true;
        while (self.pos < self.src.len) {
            if (self.src[self.pos] == ']' and !first) {
                self.pos += 1;
                if (negated) cls.invert();
                return try self.emitSingle(.{ .class = try self.addClass(cls) });
            }
            first = false;

            const ch_start = try self.readClassChar(&cls);
            if (ch_start) |c1| {
                // Check for range `c1-c2`
                if (self.pos + 1 < self.src.len and self.src[self.pos] == '-' and self.src[self.pos + 1] != ']') {
                    self.pos += 1; // skip '-'
                    const ch_end = try self.readClassChar(&cls);
                    if (ch_end) |c2| {
                        const lo = @min(c1, c2);
                        const hi = @max(c1, c2);
                        var v: usize = lo;
                        while (v <= hi) : (v += 1) {
                            cls.setWithCase(@intCast(v), self.ignore_case);
                        }
                        continue;
                    }
                }
                cls.setWithCase(c1, self.ignore_case);
            }
        }
        return error.UnclosedClass;
    }

    fn readClassChar(self: *Compiler, cls: *CharClass) CompileError!?u8 {
        if (self.pos >= self.src.len) return error.UnclosedClass;
        const c = self.src[self.pos];
        self.pos += 1;
        if (c != '\\') return c;
        if (self.pos >= self.src.len) return error.UnclosedClass;
        const esc = self.src[self.pos];
        self.pos += 1;
        switch (esc) {
            'd' => {
                cls.addDigits();
                return null;
            },
            'w' => {
                cls.addWord();
                return null;
            },
            's' => {
                cls.addSpace();
                return null;
            },
            't' => return '\t',
            'r' => return '\r',
            'n' => return '\n',
            else => return esc,
        }
    }

    fn emitSingle(self: *Compiler, inst: Inst) CompileError!Frag {
        const pc = try self.emit(inst);
        const j = try self.emit(.{ .jmp = 0 });
        var outs: PatchList = .empty;
        try outs.append(self.allocator, j);
        return .{ .start = pc, .outs = outs };
    }
};

// =============================================================================
// Unit Tests
// =============================================================================

test "Regex Thompson NFA matches Neovim/standard patterns" {
    const alloc = std.testing.allocator;

    // 1. Anchors, character classes, quantifiers, alternation
    var re1 = try Regex.compile(alloc, "^(pub )?fn [a-z_]+\\(");
    defer re1.deinit();
    const m1 = re1.findInLine("pub fn hello_world(x: u32)", 0).?;
    try std.testing.expectEqual(@as(usize, 0), m1.start);
    try std.testing.expectEqual(@as(usize, 19), m1.end);
    try std.testing.expect(re1.findInLine("  fn indented()", 0) == null);

    // 2. Smart-case & \c / \C flags
    var re_smart_low = try Regex.compile(alloc, "hello");
    defer re_smart_low.deinit();
    try std.testing.expect(re_smart_low.findInLine("HELLO", 0) != null);

    var re_smart_up = try Regex.compile(alloc, "Hello");
    defer re_smart_up.deinit();
    try std.testing.expect(re_smart_up.findInLine("hello", 0) == null);
    try std.testing.expect(re_smart_up.findInLine("Hello", 0) != null);

    var re_force_ci = try Regex.compile(alloc, "\\cHello");
    defer re_force_ci.deinit();
    try std.testing.expect(re_force_ci.findInLine("hello", 0) != null);

    // 3. Word boundaries \< \> and \d+ with bounded repeats {2,4}
    var re_word = try Regex.compile(alloc, "\\<foo\\>|\\d{2,4}");
    defer re_word.deinit();
    try std.testing.expect(re_word.findInLine("foobar", 0) == null);
    const m3 = re_word.findInLine("bar foo baz", 0).?;
    try std.testing.expectEqual(@as(usize, 4), m3.start);
    try std.testing.expectEqual(@as(usize, 7), m3.end);
    const m4 = re_word.findInLine("id=12345", 0).?;
    try std.testing.expectEqual(@as(usize, 3), m4.start);
    try std.testing.expectEqual(@as(usize, 7), m4.end);

    // 4. Alternation `|` & \V very-nomagic literal
    var re_alt = try Regex.compile(alloc, "cat|dog");
    defer re_alt.deinit();
    try std.testing.expect(re_alt.findInLine("a dog ran", 0) != null);

    var re_lit = try Regex.compile(alloc, "\\Va.b+c");
    defer re_lit.deinit();
    try std.testing.expect(re_lit.findInLine("axbbbc", 0) == null);
    try std.testing.expect(re_lit.findInLine("a.b+c", 0) != null);
}

test "Regex forward and backward Buffer search with wrap" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.initFromSlice(alloc, "func alpha() {}\nfunc beta123() {}\nfunc gamma() {}\n");
    defer buf.deinit();

    var re = try Regex.compile(alloc, "func [a-z]+\\d*\\(\\)");
    defer re.deinit();

    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(alloc);

    const m1 = (try re.findForwardInBuffer(&buf, 0, &scratch)).?;
    try std.testing.expectEqual(@as(usize, 0), m1.start);

    const m2 = (try re.findForwardInBuffer(&buf, m1.start + 1, &scratch)).?;
    try std.testing.expectEqual(buf.lineStart(1), m2.start);

    const m3 = (try re.findBackwardInBuffer(&buf, m2.start, &scratch)).?;
    try std.testing.expectEqual(@as(usize, 0), m3.start);
}

test "parseSubstitute handles :s/m./lk/gc, :%s/kll/hl, ranges, and alt delimiters" {
    const alloc = std.testing.allocator;

    var s1 = (try parseSubstitute(alloc, "s/m./lk/gc", 5, 20, null)).?;
    defer s1.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 5), s1.range.start_line);
    try std.testing.expectEqual(@as(usize, 5), s1.range.end_line);
    try std.testing.expectEqualStrings("m.", s1.pattern);
    try std.testing.expectEqualStrings("lk", s1.replacement);
    try std.testing.expect(s1.flags.global);
    try std.testing.expect(s1.flags.confirm);

    var s2 = (try parseSubstitute(alloc, "%s/kll/hl", 3, 20, null)).?;
    defer s2.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), s2.range.start_line);
    try std.testing.expectEqual(@as(usize, 19), s2.range.end_line);
    try std.testing.expectEqualStrings("kll", s2.pattern);
    try std.testing.expectEqualStrings("hl", s2.replacement);
    try std.testing.expect(!s2.flags.global);
    try std.testing.expect(!s2.flags.confirm);

    var s3 = (try parseSubstitute(alloc, "2,10s#a/b#c/d#gi", 0, 20, null)).?;
    defer s3.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), s3.range.start_line);
    try std.testing.expectEqual(@as(usize, 9), s3.range.end_line);
    try std.testing.expectEqualStrings("a/b", s3.pattern);
    try std.testing.expectEqualStrings("c/d", s3.replacement);
    try std.testing.expect(s3.flags.global);
    try std.testing.expect(s3.flags.ignore_case);

    // Replacement expansion (`&` -> matched text)
    const exp = try expandReplacement(alloc, "[&]", "hello");
    defer alloc.free(exp);
    try std.testing.expectEqualStrings("[hello]", exp);
}
