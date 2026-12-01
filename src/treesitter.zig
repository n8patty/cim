const std = @import("std");
const Allocator = std.mem.Allocator;
const Buffer = @import("buffer.zig").Buffer;
const EditEvent = @import("buffer.zig").EditEvent;
const theme = @import("theme.zig");
pub const HighlightGroup = theme.HighlightGroup;

// Compiled-in tree-sitter-zig and tree-sitter-go language constructors & highlight queries
extern fn tree_sitter_zig() callconv(.c) ?*const TSLanguage;
extern fn tree_sitter_go() callconv(.c) ?*const TSLanguage;
const zig_highlights_scm = @embedFile("zig_highlights.scm");
const go_highlights_scm = @embedFile("go_highlights.scm");

// =============================================================================
// Tree-sitter C ABI (v0.25 / v0.26 compatible)
// =============================================================================

pub const TSParser = opaque {};
pub const TSTree = opaque {};
pub const TSLanguage = opaque {};
pub const TSQuery = opaque {};
pub const TSQueryCursor = opaque {};

pub const TSPoint = extern struct {
    row: u32,
    column: u32,
};

pub const TSInputEncoding = enum(c_int) {
    utf8 = 0,
    utf16le = 1,
    utf16be = 2,
    custom = 3,
};

pub const TSInput = extern struct {
    payload: ?*anyopaque,
    read: *const fn (?*anyopaque, u32, TSPoint, *u32) callconv(.c) ?[*]const u8,
    encoding: TSInputEncoding,
    decode: ?*const anyopaque = null,
};

pub const TSInputEdit = extern struct {
    start_byte: u32,
    old_end_byte: u32,
    new_end_byte: u32,
    start_point: TSPoint,
    old_end_point: TSPoint,
    new_end_point: TSPoint,
};

pub const TSNode = extern struct {
    context: [4]u32,
    id: ?*const anyopaque,
    tree: ?*const TSTree,
};

pub const TSQueryCapture = extern struct {
    node: TSNode,
    index: u32,
};

pub const TSQueryMatch = extern struct {
    id: u32,
    pattern_index: u16,
    capture_count: u16,
    captures: [*]const TSQueryCapture,
};

pub const TSQueryError = enum(c_int) {
    none = 0,
    syntax = 1,
    node_type = 2,
    field = 3,
    capture = 4,
    structure = 5,
    language = 6,
};

pub const HighlightSpan = struct {
    start_byte: usize,
    end_byte: usize,
    group: HighlightGroup,
};

pub const FunctionSpan = struct {
    start: usize,
    end: usize,
    linewise: bool,
};

/// Dynamic handle to `libtree-sitter.so` loaded once at startup.
pub const TsRuntime = struct {
    lib: std.DynLib,
    ts_parser_new: *const fn () callconv(.c) ?*TSParser,
    ts_parser_delete: *const fn (*TSParser) callconv(.c) void,
    ts_parser_set_language: *const fn (*TSParser, ?*const TSLanguage) callconv(.c) bool,
    ts_parser_parse: *const fn (*TSParser, ?*const TSTree, TSInput) callconv(.c) ?*TSTree,
    ts_tree_edit: *const fn (*TSTree, *const TSInputEdit) callconv(.c) void,
    ts_tree_delete: *const fn (*TSTree) callconv(.c) void,
    ts_tree_root_node: *const fn (*const TSTree) callconv(.c) TSNode,
    ts_node_start_byte: *const fn (TSNode) callconv(.c) u32,
    ts_node_end_byte: *const fn (TSNode) callconv(.c) u32,
    ts_node_type: *const fn (TSNode) callconv(.c) [*:0]const u8,
    ts_node_is_null: *const fn (TSNode) callconv(.c) bool,
    ts_node_parent: *const fn (TSNode) callconv(.c) TSNode,
    ts_node_child_count: *const fn (TSNode) callconv(.c) u32,
    ts_node_child: *const fn (TSNode, u32) callconv(.c) TSNode,
    ts_node_child_by_field_name: *const fn (TSNode, [*]const u8, u32) callconv(.c) TSNode,
    ts_node_descendant_for_byte_range: *const fn (TSNode, u32, u32) callconv(.c) TSNode,
    ts_query_new: *const fn (*const TSLanguage, [*]const u8, u32, *u32, *TSQueryError) callconv(.c) ?*TSQuery,
    ts_query_delete: *const fn (*TSQuery) callconv(.c) void,
    ts_query_capture_name_for_id: *const fn (*const TSQuery, u32, *u32) callconv(.c) [*]const u8,
    ts_query_capture_count: *const fn (*const TSQuery) callconv(.c) u32,
    ts_query_cursor_new: *const fn () callconv(.c) ?*TSQueryCursor,
    ts_query_cursor_delete: *const fn (*TSQueryCursor) callconv(.c) void,
    ts_query_cursor_set_byte_range: *const fn (*TSQueryCursor, u32, u32) callconv(.c) bool,
    ts_query_cursor_exec: *const fn (*TSQueryCursor, *const TSQuery, TSNode) callconv(.c) void,
    ts_query_cursor_next_capture: *const fn (*TSQueryCursor, *TSQueryMatch, *u32) callconv(.c) bool,

    pub fn load() ?TsRuntime {
        const candidates = [_][]const u8{
            "libtree-sitter.so.0",
            "libtree-sitter.so.0.26",
            "libtree-sitter.so.0.25",
            "libtree-sitter.so",
            "/usr/lib64/libtree-sitter.so.0",
            "/usr/lib/libtree-sitter.so.0",
            "/usr/local/lib/libtree-sitter.so",
        };
        var lib: ?std.DynLib = null;
        for (candidates) |path| {
            if (std.DynLib.open(path)) |opened| {
                lib = opened;
                break;
            } else |_| {}
        }
        var dlib = lib orelse return null;

        return .{
            .lib = dlib,
            .ts_parser_new = dlib.lookup(*const fn () callconv(.c) ?*TSParser, "ts_parser_new") orelse return null,
            .ts_parser_delete = dlib.lookup(*const fn (*TSParser) callconv(.c) void, "ts_parser_delete") orelse return null,
            .ts_parser_set_language = dlib.lookup(*const fn (*TSParser, ?*const TSLanguage) callconv(.c) bool, "ts_parser_set_language") orelse return null,
            .ts_parser_parse = dlib.lookup(*const fn (*TSParser, ?*const TSTree, TSInput) callconv(.c) ?*TSTree, "ts_parser_parse") orelse return null,
            .ts_tree_edit = dlib.lookup(*const fn (*TSTree, *const TSInputEdit) callconv(.c) void, "ts_tree_edit") orelse return null,
            .ts_tree_delete = dlib.lookup(*const fn (*TSTree) callconv(.c) void, "ts_tree_delete") orelse return null,
            .ts_tree_root_node = dlib.lookup(*const fn (*const TSTree) callconv(.c) TSNode, "ts_tree_root_node") orelse return null,
            .ts_node_start_byte = dlib.lookup(*const fn (TSNode) callconv(.c) u32, "ts_node_start_byte") orelse return null,
            .ts_node_end_byte = dlib.lookup(*const fn (TSNode) callconv(.c) u32, "ts_node_end_byte") orelse return null,
            .ts_node_type = dlib.lookup(*const fn (TSNode) callconv(.c) [*:0]const u8, "ts_node_type") orelse return null,
            .ts_node_is_null = dlib.lookup(*const fn (TSNode) callconv(.c) bool, "ts_node_is_null") orelse return null,
            .ts_node_parent = dlib.lookup(*const fn (TSNode) callconv(.c) TSNode, "ts_node_parent") orelse return null,
            .ts_node_child_count = dlib.lookup(*const fn (TSNode) callconv(.c) u32, "ts_node_child_count") orelse return null,
            .ts_node_child = dlib.lookup(*const fn (TSNode, u32) callconv(.c) TSNode, "ts_node_child") orelse return null,
            .ts_node_child_by_field_name = dlib.lookup(*const fn (TSNode, [*]const u8, u32) callconv(.c) TSNode, "ts_node_child_by_field_name") orelse return null,
            .ts_node_descendant_for_byte_range = dlib.lookup(*const fn (TSNode, u32, u32) callconv(.c) TSNode, "ts_node_descendant_for_byte_range") orelse return null,
            .ts_query_new = dlib.lookup(*const fn (*const TSLanguage, [*]const u8, u32, *u32, *TSQueryError) callconv(.c) ?*TSQuery, "ts_query_new") orelse return null,
            .ts_query_delete = dlib.lookup(*const fn (*TSQuery) callconv(.c) void, "ts_query_delete") orelse return null,
            .ts_query_capture_name_for_id = dlib.lookup(*const fn (*const TSQuery, u32, *u32) callconv(.c) [*]const u8, "ts_query_capture_name_for_id") orelse return null,
            .ts_query_capture_count = dlib.lookup(*const fn (*const TSQuery) callconv(.c) u32, "ts_query_capture_count") orelse return null,
            .ts_query_cursor_new = dlib.lookup(*const fn () callconv(.c) ?*TSQueryCursor, "ts_query_cursor_new") orelse return null,
            .ts_query_cursor_delete = dlib.lookup(*const fn (*TSQueryCursor) callconv(.c) void, "ts_query_cursor_delete") orelse return null,
            .ts_query_cursor_set_byte_range = dlib.lookup(*const fn (*TSQueryCursor, u32, u32) callconv(.c) bool, "ts_query_cursor_set_byte_range") orelse return null,
            .ts_query_cursor_exec = dlib.lookup(*const fn (*TSQueryCursor, *const TSQuery, TSNode) callconv(.c) void, "ts_query_cursor_exec") orelse return null,
            .ts_query_cursor_next_capture = dlib.lookup(*const fn (*TSQueryCursor, *TSQueryMatch, *u32) callconv(.c) bool, "ts_query_cursor_next_capture") orelse return null,
        };
    }

    pub fn deinit(self: *TsRuntime) void {
        self.lib.close();
    }
};

/// Zero-copy Tree-sitter read callback directly over `Buffer`'s gap buffer!
fn bufferReadCallback(
    payload: ?*anyopaque,
    byte_index: u32,
    _: TSPoint,
    bytes_read: *u32,
) callconv(.c) ?[*]const u8 {
    const buf: *const Buffer = @ptrCast(@alignCast(payload orelse {
        bytes_read.* = 0;
        return null;
    }));
    const slice = buf.sliceFrom(byte_index);
    bytes_read.* = @intCast(slice.len);
    if (slice.len == 0) return null;
    return slice.ptr;
}

pub const LanguageId = enum {
    none,
    zig,
    c,
    lua,
    markdown,
    mt,
    vim,
    rust,
    python,
    go,
    javascript,
    typescript,
    json,
    toml,

    pub fn fromPath(path: []const u8) LanguageId {
        const ext = std.fs.path.extension(path);
        if (std.mem.eql(u8, ext, ".zig") or std.mem.eql(u8, ext, ".zon")) return .zig;
        if (std.mem.eql(u8, ext, ".c") or std.mem.eql(u8, ext, ".h")) return .c;
        if (std.mem.eql(u8, ext, ".lua")) return .lua;
        if (std.mem.eql(u8, ext, ".md") or std.mem.eql(u8, ext, ".markdown")) return .markdown;
        if (std.ascii.eqlIgnoreCase(ext, ".mt")) return .mt;
        if (std.mem.eql(u8, ext, ".vim")) return .vim;
        if (std.mem.eql(u8, ext, ".rs")) return .rust;
        if (std.mem.eql(u8, ext, ".py")) return .python;
        if (std.mem.eql(u8, ext, ".go")) return .go;
        if (std.mem.eql(u8, ext, ".js") or std.mem.eql(u8, ext, ".mjs")) return .javascript;
        if (std.mem.eql(u8, ext, ".ts") or std.mem.eql(u8, ext, ".tsx")) return .typescript;
        if (std.mem.eql(u8, ext, ".json")) return .json;
        if (std.mem.eql(u8, ext, ".toml")) return .toml;
        return .none;
    }

    pub fn tsName(self: LanguageId) ?[]const u8 {
        return switch (self) {
            .none, .toml, .mt => null,
            .zig => "zig",
            .c => "c",
            .lua => "lua",
            .markdown => "markdown",
            .vim => "vim",
            .rust => "rust",
            .python => "python",
            .go => "go",
            .javascript => "javascript",
            .typescript => "typescript",
            .json => "json",
        };
    }

    pub fn displayName(self: LanguageId) []const u8 {
        return switch (self) {
            .none => "text",
            .zig => "zig",
            .c => "c",
            .lua => "lua",
            .markdown => "markdown",
            .mt => "mt",
            .vim => "vim",
            .rust => "rust",
            .python => "python",
            .go => "go",
            .javascript => "js",
            .typescript => "ts",
            .json => "json",
            .toml => "toml",
        };
    }
};

/// Per-buffer Tree-sitter incremental syntax highlighter (with fast lexical fallback
/// for languages whose dynamic `.so` grammar is not installed yet).
pub const Highlighter = struct {
    allocator: Allocator,
    rt: ?*const TsRuntime,
    lang_id: LanguageId = .none,

    grammar_lib: ?std.DynLib = null,
    parser: ?*TSParser = null,
    tree: ?*TSTree = null,
    query: ?*TSQuery = null,
    cursor: ?*TSQueryCursor = null,
    capture_groups: []HighlightGroup = &.{},
    parsed_version: u64 = 0,
    using_treesitter: bool = false,

    pub fn init(allocator: Allocator, rt: ?*const TsRuntime) Highlighter {
        return .{
            .allocator = allocator,
            .rt = rt,
        };
    }

    pub fn deinit(self: *Highlighter) void {
        self.resetTs();
    }

    fn resetTs(self: *Highlighter) void {
        if (self.rt) |rt| {
            if (self.cursor) |c| rt.ts_query_cursor_delete(c);
            if (self.query) |q| rt.ts_query_delete(q);
            if (self.tree) |t| rt.ts_tree_delete(t);
            if (self.parser) |p| rt.ts_parser_delete(p);
        }
        self.cursor = null;
        self.query = null;
        self.tree = null;
        self.parser = null;
        if (self.capture_groups.len > 0) {
            self.allocator.free(self.capture_groups);
            self.capture_groups = &.{};
        }
        if (self.grammar_lib) |*gl| {
            gl.close();
            self.grammar_lib = null;
        }
        self.using_treesitter = false;
        self.parsed_version = 0;
    }

    pub fn setLanguage(self: *Highlighter, io: std.Io, lang_id: LanguageId, home_dir: ?[]const u8) void {
        if (self.lang_id == lang_id and (self.using_treesitter or lang_id == .none)) return;
        self.resetTs();
        self.lang_id = lang_id;

        const rt = self.rt orelse return;
        const ts_name = lang_id.tsName() orelse return;

        var ts_lang: ?*const TSLanguage = null;
        var query_owned: ?[]u8 = null;
        defer if (query_owned) |q| self.allocator.free(q);
        var query_src: ?[]const u8 = null;

        if (lang_id == .zig) {
            // Built-in compiled tree-sitter-zig!
            ts_lang = tree_sitter_zig();
            query_src = zig_highlights_scm;
        } else if (lang_id == .go) {
            // Built-in compiled tree-sitter-go!
            ts_lang = tree_sitter_go();
            query_src = go_highlights_scm;
        } else {
            // Dynamically discover `.so` grammar parser on the system
            if (self.loadDynamicGrammar(ts_name, home_dir)) |lang_ptr| {
                ts_lang = lang_ptr;
                query_owned = loadHighlightsQuery(self.allocator, io, ts_name, home_dir);
                query_src = query_owned;
            }
        }

        const language = ts_lang orelse return;
        const parser = rt.ts_parser_new() orelse return;
        if (!rt.ts_parser_set_language(parser, language)) {
            rt.ts_parser_delete(parser);
            return;
        }
        self.parser = parser;

        if (query_src) |qsrc| {
            var err_off: u32 = 0;
            var err_type: TSQueryError = .none;
            if (rt.ts_query_new(language, qsrc.ptr, @intCast(qsrc.len), &err_off, &err_type)) |q| {
                self.query = q;
                self.cursor = rt.ts_query_cursor_new();
                const cap_count = rt.ts_query_capture_count(q);
                const groups = self.allocator.alloc(HighlightGroup, cap_count) catch return;
                for (0..cap_count) |i| {
                    var name_len: u32 = 0;
                    const name_ptr = rt.ts_query_capture_name_for_id(q, @intCast(i), &name_len);
                    groups[i] = theme.captureNameToGroup(name_ptr[0..name_len]);
                }
                self.capture_groups = groups;
                self.using_treesitter = true;
            }
        }
    }

    fn loadDynamicGrammar(self: *Highlighter, name: []const u8, home_dir: ?[]const u8) ?*const TSLanguage {
        const prefixes = [_][]const u8{
            "./parsers",
            "/usr/lib64/nvim/parser",
            "/usr/lib/nvim/parser",
            "/usr/lib64/tree-sitter",
            "/usr/lib/tree-sitter",
            "/usr/local/lib/tree-sitter",
        };
        var path_buf: [512]u8 = undefined;
        var sym_buf: [128]u8 = undefined;
        const sym_name = std.fmt.bufPrintZ(&sym_buf, "tree_sitter_{s}", .{name}) catch return null;

        for (prefixes) |dir| {
            const p = std.fmt.bufPrint(&path_buf, "{s}/{s}.so", .{ dir, name }) catch continue;
            if (std.DynLib.open(p)) |opened| {
                var lib = opened;
                if (lib.lookup(*const fn () callconv(.c) ?*const TSLanguage, sym_name)) |ctor| {
                    self.grammar_lib = lib;
                    return ctor();
                }
                lib.close();
            } else |_| {}
        }

        if (home_dir) |home| {
            const user_dirs = [_][]const u8{
                ".local/share/cim/parsers",
                ".local/share/nvim/site/parser",
            };
            for (user_dirs) |rel| {
                const p = std.fmt.bufPrint(&path_buf, "{s}/{s}/{s}.so", .{ home, rel, name }) catch continue;
                if (std.DynLib.open(p)) |opened| {
                    var lib = opened;
                    if (lib.lookup(*const fn () callconv(.c) ?*const TSLanguage, sym_name)) |ctor| {
                        self.grammar_lib = lib;
                        return ctor();
                    }
                    lib.close();
                } else |_| {}
            }
        }
        return null;
    }

    /// Incrementally update the Tree-sitter syntax tree using pending `Buffer` edits.
    pub fn update(self: *Highlighter, buf: *Buffer) void {
        const rt = self.rt orelse return;
        const parser = self.parser orelse return;
        if (!self.using_treesitter) return;

        if (self.parsed_version == buf.version and self.tree != null) return;

        if (self.tree) |tree| {
            for (buf.pending_edits.items) |ev| {
                const ts_edit = TSInputEdit{
                    .start_byte = @intCast(ev.start_byte),
                    .old_end_byte = @intCast(ev.old_end_byte),
                    .new_end_byte = @intCast(ev.new_end_byte),
                    .start_point = .{ .row = ev.start_point.row, .column = ev.start_point.col },
                    .old_end_point = .{ .row = ev.old_end_point.row, .column = ev.old_end_point.col },
                    .new_end_point = .{ .row = ev.new_end_point.row, .column = ev.new_end_point.col },
                };
                rt.ts_tree_edit(tree, &ts_edit);
            }
        }
        buf.pending_edits.clearRetainingCapacity();

        const input = TSInput{
            .payload = @ptrCast(buf),
            .read = bufferReadCallback,
            .encoding = .utf8,
            .decode = null,
        };
        const new_tree = rt.ts_parser_parse(parser, self.tree, input);
        if (self.tree) |old| rt.ts_tree_delete(old);
        self.tree = new_tree;
        self.parsed_version = buf.version;
    }

    /// Collect syntax highlight spans strictly within `[start_byte .. end_byte)` (the viewport!).
    /// Runs in microseconds even on multi-megabyte files because Tree-sitter prunes out-of-range nodes.
    pub fn queryViewport(
        self: *Highlighter,
        buf: *const Buffer,
        start_byte: usize,
        end_byte: usize,
        out: *std.ArrayList(HighlightSpan),
    ) !void {
        out.clearRetainingCapacity();
        if (end_byte <= start_byte) return;

        if (self.using_treesitter) {
            const rt = self.rt.?;
            const tree = self.tree orelse return;
            const query = self.query orelse return;
            const cursor = self.cursor orelse return;

            _ = rt.ts_query_cursor_set_byte_range(cursor, @intCast(start_byte), @intCast(end_byte));
            rt.ts_query_cursor_exec(cursor, query, rt.ts_tree_root_node(tree));

            var match: TSQueryMatch = undefined;
            var cap_idx: u32 = 0;
            while (rt.ts_query_cursor_next_capture(cursor, &match, &cap_idx)) {
                const cap = match.captures[cap_idx];
                if (cap.index >= self.capture_groups.len) continue;
                const group = self.capture_groups[cap.index];
                if (group == .normal) continue;
                const sb: usize = rt.ts_node_start_byte(cap.node);
                const eb: usize = rt.ts_node_end_byte(cap.node);
                if (eb <= start_byte or sb >= end_byte or eb <= sb) continue;
                try out.append(self.allocator, .{
                    .start_byte = @max(sb, start_byte),
                    .end_byte = @min(eb, end_byte),
                    .group = group,
                });
            }
            return;
        }

        // Fast built-in lexical fallback for languages without an installed `.so` grammar
        if (self.lang_id != .none) {
            try lexicalFallbackHighlight(self.allocator, buf, self.lang_id, start_byte, end_byte, out);
        }
    }

    /// Find the enclosing function text object (`af` = around function, `if` = inside function body)
    /// using the live Tree-sitter AST.
    pub fn findFunctionObject(self: *Highlighter, buf: *Buffer, cursor: usize, around: bool) ?FunctionSpan {
        if (!self.using_treesitter) return null;
        self.update(buf);
        const rt = self.rt orelse return null;
        const tree = self.tree orelse return null;
        if (buf.len() == 0) return null;

        const root = rt.ts_tree_root_node(tree);
        const clamped = @min(cursor, buf.len() - 1);

        // Try cursor byte first; if on leading whitespace of a function line, try first non-blank on line
        var fn_node = findEnclosingFunctionNode(rt, root, @intCast(clamped));
        if (fn_node == null) {
            const line = buf.byteToLine(clamped);
            const ls = buf.lineStart(line);
            const le = buf.lineEnd(line);
            var nb = ls;
            while (nb < le and (buf.byteAt(nb) == ' ' or buf.byteAt(nb) == '\t')) : (nb += 1) {}
            if (nb < le and nb != clamped) {
                fn_node = findEnclosingFunctionNode(rt, root, @intCast(nb));
            }
        }
        const node = fn_node orelse return null;

        if (around) {
            var start: usize = rt.ts_node_start_byte(node);
            var end: usize = rt.ts_node_end_byte(node);

            // Include leading indentation on the function's opening line if nothing else precedes it
            const start_line = buf.byteToLine(start);
            const ls = buf.lineStart(start_line);
            var only_ws = true;
            var p = ls;
            while (p < start) : (p += 1) {
                const c = buf.byteAt(p);
                if (c != ' ' and c != '\t') {
                    only_ws = false;
                    break;
                }
            }
            if (only_ws) start = ls;

            // Check if function ends at end of its line -> make linewise so `daf` removes the line cleanly
            const end_line = buf.byteToLine(if (end > 0) end - 1 else 0);
            const le = buf.lineEnd(end_line);
            var trailing_ws_only = true;
            p = end;
            while (p < le) : (p += 1) {
                const c = buf.byteAt(p);
                if (c != ' ' and c != '\t') {
                    trailing_ws_only = false;
                    break;
                }
            }
            const linewise = only_ws and trailing_ws_only;
            if (linewise) {
                end = if (le < buf.len()) le + 1 else le;
            }
            return .{ .start = start, .end = end, .linewise = linewise };
        }

        // Inside function (`if`): locate the function body node (`body` field or block child)
        const body = findFunctionBodyNode(rt, node) orelse return null;
        const bstart: usize = rt.ts_node_start_byte(body);
        const bend: usize = rt.ts_node_end_byte(body);
        if (bend <= bstart) return null;

        // Brace-delimited body `{ ... }` (Go, Zig, C, Rust, JS/TS, etc.)
        if (buf.byteAt(bstart) == '{' and buf.byteAt(bend - 1) == '}') {
            const inner_open = bstart + 1;
            const inner_close = bend - 1;
            const open_line = buf.byteToLine(bstart);
            const close_line = buf.byteToLine(inner_close);

            if (close_line > open_line) {
                // Multi-line function body: select the lines strictly between `{` and `}`
                const first_body_line = open_line + 1;
                if (first_body_line >= close_line) {
                    // Empty multi-line body `{\n}`: span right at start of close_line
                    const pos = buf.lineStart(close_line);
                    return .{ .start = pos, .end = pos, .linewise = false };
                }
                const s = buf.lineStart(first_body_line);
                const last_body_end = buf.lineEnd(close_line - 1);
                const e = if (last_body_end < buf.len()) last_body_end + 1 else last_body_end;
                return .{ .start = s, .end = e, .linewise = true };
            }
            // Single-line body `{ return x }`
            return .{ .start = inner_open, .end = inner_close, .linewise = false };
        }

        // Non-brace body (e.g. Python / Lua)
        return .{ .start = bstart, .end = bend, .linewise = false };
    }

    /// Find the next (`forward == true`, `]f`) or previous (`forward == false`, `[f`)
    /// function start byte offset relative to `cursor`.
    pub fn findAdjacentFunction(self: *Highlighter, buf: *Buffer, cursor: usize, forward: bool) ?usize {
        if (!self.using_treesitter) return null;
        self.update(buf);
        const rt = self.rt orelse return null;
        const tree = self.tree orelse return null;
        const root = rt.ts_tree_root_node(tree);

        var best: ?usize = null;
        collectAdjacentFn(rt, root, cursor, forward, &best);
        return best;
    }
};

fn isFunctionNodeType(t: []const u8) bool {
    const names = [_][]const u8{
        "function_declaration",
        "method_declaration",
        "func_literal",
        "function_definition",
        "function_item",
        "method_definition",
        "function_expression",
        "arrow_function",
        "closure_expression",
    };
    for (names) |n| {
        if (std.mem.eql(u8, t, n)) return true;
    }
    return false;
}

fn isBodyNodeType(t: []const u8) bool {
    const names = [_][]const u8{
        "block",
        "compound_statement",
        "statement_block",
        "block_statement",
    };
    for (names) |n| {
        if (std.mem.eql(u8, t, n)) return true;
    }
    return false;
}

fn findEnclosingFunctionNode(rt: *const TsRuntime, root: TSNode, byte_pos: u32) ?TSNode {
    var node = rt.ts_node_descendant_for_byte_range(root, byte_pos, byte_pos);
    while (!rt.ts_node_is_null(node)) {
        const t = std.mem.span(rt.ts_node_type(node));
        if (isFunctionNodeType(t)) return node;
        node = rt.ts_node_parent(node);
    }
    return null;
}

fn findFunctionBodyNode(rt: *const TsRuntime, fn_node: TSNode) ?TSNode {
    const by_field = rt.ts_node_child_by_field_name(fn_node, "body", 4);
    if (!rt.ts_node_is_null(by_field)) return by_field;

    // Fallback: scan children from the end for a `block` / `compound_statement` node
    const count = rt.ts_node_child_count(fn_node);
    var i: u32 = count;
    while (i > 0) {
        i -= 1;
        const child = rt.ts_node_child(fn_node, i);
        if (rt.ts_node_is_null(child)) continue;
        const t = std.mem.span(rt.ts_node_type(child));
        if (isBodyNodeType(t)) return child;
    }
    return null;
}

fn collectAdjacentFn(rt: *const TsRuntime, node: TSNode, cursor: usize, forward: bool, best: *?usize) void {
    if (rt.ts_node_is_null(node)) return;
    const t = std.mem.span(rt.ts_node_type(node));
    if (isFunctionNodeType(t)) {
        const sb: usize = rt.ts_node_start_byte(node);
        if (forward) {
            if (sb > cursor) {
                if (best.* == null or sb < best.*.?) best.* = sb;
            }
        } else {
            if (sb < cursor) {
                if (best.* == null or sb > best.*.?) best.* = sb;
            }
        }
    }
    const count = rt.ts_node_child_count(node);
    for (0..count) |i| {
        const child = rt.ts_node_child(node, @intCast(i));
        collectAdjacentFn(rt, child, cursor, forward, best);
    }
}

fn loadHighlightsQuery(allocator: Allocator, io: std.Io, name: []const u8, home_dir: ?[]const u8) ?[]u8 {
    const dirs = [_][]const u8{
        "./queries",
        "/usr/share/nvim/runtime/queries",
        "/usr/share/tree-sitter/queries",
    };
    var path_buf: [512]u8 = undefined;
    for (dirs) |dir| {
        const p = std.fmt.bufPrint(&path_buf, "{s}/{s}/highlights.scm", .{ dir, name }) catch continue;
        if (std.Io.Dir.cwd().readFileAlloc(io, p, allocator, .limited(512 * 1024))) |content| {
            return content;
        } else |_| {}
    }
    if (home_dir) |home| {
        const p = std.fmt.bufPrint(&path_buf, "{s}/.local/share/cim/queries/{s}/highlights.scm", .{ home, name }) catch return null;
        if (std.Io.Dir.cwd().readFileAlloc(io, p, allocator, .limited(512 * 1024))) |content| {
            return content;
        } else |_| {}
    }
    return null;
}

/// Fast viewport-only lexical highlighter fallback for languages without a `.so` grammar.
fn lexicalFallbackHighlight(
    allocator: Allocator,
    buf: *const Buffer,
    lang: LanguageId,
    start_byte: usize,
    end_byte: usize,
    out: *std.ArrayList(HighlightSpan),
) !void {
    if (lang == .mt) {
        try highlightMt(allocator, buf, start_byte, end_byte, out);
        return;
    }
    const is_hash_comment = (lang == .python or lang == .toml);
    var pos = start_byte;
    while (pos < end_byte) {
        const b = buf.byteAt(pos);

        // Line comments
        if ((b == '/' and pos + 1 < end_byte and buf.byteAt(pos + 1) == '/') or
            (is_hash_comment and b == '#'))
        {
            const s = pos;
            while (pos < end_byte and buf.byteAt(pos) != '\n') pos += 1;
            try out.append(allocator, .{ .start_byte = s, .end_byte = pos, .group = .comment });
            continue;
        }

        // Strings
        if (b == '"' or b == '\'') {
            const quote = b;
            const s = pos;
            pos += 1;
            while (pos < end_byte) {
                const c = buf.byteAt(pos);
                if (c == '\\' and pos + 1 < end_byte) {
                    pos += 2;
                    continue;
                }
                pos += 1;
                if (c == quote or c == '\n') break;
            }
            try out.append(allocator, .{ .start_byte = s, .end_byte = pos, .group = .string });
            continue;
        }

        // Numbers
        if (std.ascii.isDigit(b)) {
            const s = pos;
            while (pos < end_byte and (std.ascii.isAlphanumeric(buf.byteAt(pos)) or buf.byteAt(pos) == '_' or buf.byteAt(pos) == '.')) {
                pos += 1;
            }
            try out.append(allocator, .{ .start_byte = s, .end_byte = pos, .group = .number });
            continue;
        }

        // Identifiers / keywords
        if (std.ascii.isAlphabetic(b) or b == '_') {
            const s = pos;
            var word_buf: [64]u8 = undefined;
            var wlen: usize = 0;
            while (pos < end_byte) {
                const c = buf.byteAt(pos);
                if (!std.ascii.isAlphanumeric(c) and c != '_') break;
                if (wlen < word_buf.len) {
                    word_buf[wlen] = c;
                    wlen += 1;
                }
                pos += 1;
            }
            const word = word_buf[0..wlen];
            if (isCommonKeyword(word)) {
                try out.append(allocator, .{ .start_byte = s, .end_byte = pos, .group = .keyword });
            } else if (std.mem.eql(u8, word, "true") or std.mem.eql(u8, word, "false") or std.mem.eql(u8, word, "null") or std.mem.eql(u8, word, "None")) {
                try out.append(allocator, .{ .start_byte = s, .end_byte = pos, .group = .boolean });
            } else if (wlen > 0 and std.ascii.isUpper(word[0])) {
                try out.append(allocator, .{ .start_byte = s, .end_byte = pos, .group = .type });
            } else if (pos < end_byte and buf.byteAt(pos) == '(') {
                try out.append(allocator, .{ .start_byte = s, .end_byte = pos, .group = .function });
            }
            continue;
        }

        pos += 1;
    }
}

/// Dedicated syntax highlighter for `.mt` plain-text notes:
/// YAML frontmatter (`--- ... ---`), wikilinks/backlinks (`[[target|alias]]`),
/// image links (`![[img.png]]`), and `#tags`.
fn highlightMt(
    allocator: Allocator,
    buf: *const Buffer,
    start_byte: usize,
    end_byte: usize,
    out: *std.ArrayList(HighlightSpan),
) !void {
    const total_lines = buf.lineCount();
    if (total_lines == 0) return;

    // Detect YAML frontmatter line range `[0 .. fm_end_line]`
    var fm_end_line: ?usize = null;
    {
        var l0_end = buf.lineEnd(0);
        if (l0_end > 0 and buf.byteAt(l0_end - 1) == '\r') l0_end -= 1;
        if (l0_end == 3 and buf.byteAt(0) == '-' and buf.byteAt(1) == '-' and buf.byteAt(2) == '-') {
            var r: usize = 1;
            const scan_cap = @min(total_lines, 128);
            while (r < scan_cap) : (r += 1) {
                const ls = buf.lineStart(r);
                var le = buf.lineEnd(r);
                if (le > ls and buf.byteAt(le - 1) == '\r') le -= 1;
                if (le - ls == 3 and
                    ((buf.byteAt(ls) == '-' and buf.byteAt(ls + 1) == '-' and buf.byteAt(ls + 2) == '-') or
                    (buf.byteAt(ls) == '.' and buf.byteAt(ls + 1) == '.' and buf.byteAt(ls + 2) == '.')))
                {
                    fm_end_line = r;
                    break;
                }
            }
        }
    }

    const first_line = buf.byteToLine(start_byte);
    const last_line = buf.byteToLine(if (end_byte > start_byte) end_byte - 1 else start_byte);

    var line_idx = first_line;
    while (line_idx <= last_line and line_idx < total_lines) : (line_idx += 1) {
        const ls = buf.lineStart(line_idx);
        const le = buf.lineEnd(line_idx);
        if (ls >= le) continue;

        // 1. Inside YAML frontmatter
        if (fm_end_line) |fme| {
            if (line_idx == 0 or line_idx == fme) {
                try out.append(allocator, .{ .start_byte = ls, .end_byte = le, .group = .comment });
                continue;
            }
            if (line_idx < fme) {
                // Find key: value
                var p = ls;
                while (p < le and (buf.byteAt(p) == ' ' or buf.byteAt(p) == '\t')) : (p += 1) {}
                if (p < le and buf.byteAt(p) == '#') {
                    try out.append(allocator, .{ .start_byte = p, .end_byte = le, .group = .comment });
                    continue;
                }
                if (p + 1 < le and buf.byteAt(p) == '-' and buf.byteAt(p + 1) == ' ') {
                    try out.append(allocator, .{ .start_byte = p, .end_byte = p + 1, .group = .operator });
                    if (p + 2 < le) {
                        try out.append(allocator, .{ .start_byte = p + 2, .end_byte = le, .group = .string });
                    }
                    continue;
                }
                var colon: ?usize = null;
                var scan = p;
                while (scan < le) : (scan += 1) {
                    if (buf.byteAt(scan) == ':') {
                        colon = scan;
                        break;
                    }
                }
                if (colon) |col_pos| {
                    try out.append(allocator, .{ .start_byte = p, .end_byte = col_pos, .group = .property });
                    try out.append(allocator, .{ .start_byte = col_pos, .end_byte = col_pos + 1, .group = .operator });
                    var vstart = col_pos + 1;
                    while (vstart < le and (buf.byteAt(vstart) == ' ' or buf.byteAt(vstart) == '\t')) : (vstart += 1) {}
                    if (vstart < le) {
                        try out.append(allocator, .{ .start_byte = vstart, .end_byte = le, .group = .string });
                    }
                }
                continue;
            }
        }

        // 2. Plain-text inline scan: ONLY `![[image]]`, `[[backlink|alias]]`, and `#tag` (no markdown formatting/preview)
        var p = ls;
        while (p < le) {
            const c = buf.byteAt(p);

            // Embedded image link `![[...]]`
            if (c == '!' and p + 2 < le and buf.byteAt(p + 1) == '[' and buf.byteAt(p + 2) == '[') {
                var e = p + 3;
                while (e + 1 < le and !(buf.byteAt(e) == ']' and buf.byteAt(e + 1) == ']')) : (e += 1) {}
                if (e + 1 < le) {
                    try out.append(allocator, .{ .start_byte = p, .end_byte = p + 3, .group = .operator });
                    try out.append(allocator, .{ .start_byte = p + 3, .end_byte = e, .group = .tag });
                    try out.append(allocator, .{ .start_byte = e, .end_byte = e + 2, .group = .operator });
                    p = e + 2;
                    continue;
                }
            }

            // Wikilink / backlink `[[target#section|alias]]`
            if (c == '[' and p + 1 < le and buf.byteAt(p + 1) == '[') {
                var e = p + 2;
                var bar: ?usize = null;
                while (e + 1 < le and !(buf.byteAt(e) == ']' and buf.byteAt(e + 1) == ']')) : (e += 1) {
                    if (buf.byteAt(e) == '|' and bar == null) bar = e;
                }
                if (e + 1 < le) {
                    try out.append(allocator, .{ .start_byte = p, .end_byte = p + 2, .group = .operator });
                    if (bar) |bp| {
                        try out.append(allocator, .{ .start_byte = p + 2, .end_byte = bp, .group = .function });
                        try out.append(allocator, .{ .start_byte = bp, .end_byte = bp + 1, .group = .operator });
                        try out.append(allocator, .{ .start_byte = bp + 1, .end_byte = e, .group = .string });
                    } else {
                        try out.append(allocator, .{ .start_byte = p + 2, .end_byte = e, .group = .function });
                    }
                    try out.append(allocator, .{ .start_byte = e, .end_byte = e + 2, .group = .operator });
                    p = e + 2;
                    continue;
                }
            }

            // Inline `#tag`
            if (c == '#' and (p == ls or buf.byteAt(p - 1) == ' ' or buf.byteAt(p - 1) == '\t' or buf.byteAt(p - 1) == ',')) {
                var e = p + 1;
                while (e < le) : (e += 1) {
                    const tc = buf.byteAt(e);
                    if (!(std.ascii.isAlphanumeric(tc) or tc == '_' or tc == '-' or tc == '/')) break;
                }
                if (e > p + 1 and !std.ascii.isDigit(buf.byteAt(p + 1))) {
                    try out.append(allocator, .{ .start_byte = p, .end_byte = e, .group = .attribute });
                    p = e;
                    continue;
                }
            }

            p += 1;
        }
    }
}

fn isCommonKeyword(w: []const u8) bool {
    const kws = [_][]const u8{
        "fn",       "def",      "func",    "function", "const",  "let",      "var",
        "mut",      "pub",      "struct",  "enum",     "union",  "class",    "impl",
        "trait",    "type",     "if",      "else",     "elif",   "match",    "switch",
        "case",     "for",      "while",   "loop",     "break",  "continue", "return",
        "import",   "from",     "export",  "package",  "use",    "mod",      "async",
        "await",    "try",      "catch",   "defer",    "errdefer", "comptime", "inline",
        "extern",   "in",       "as",      "self",     "Self",   "interface",
    };
    for (kws) |kw| {
        if (std.mem.eql(u8, w, kw)) return true;
    }
    return false;
}

// =============================================================================
// Unit Tests
// =============================================================================

test "Tree-sitter native Zig grammar parses and highlights Buffer incrementally" {
    const alloc = std.testing.allocator;
    var rt = TsRuntime.load() orelse return; // Skip only if libtree-sitter not present
    defer rt.deinit();

    var buf = try Buffer.initFromSlice(alloc,
        \\const std = @import("std");
        \\pub fn main() void {
        \\    const x: u32 = 42;
        \\    // hello nord
        \\    _ = x;
        \\}
    );
    defer buf.deinit();

    var hl = Highlighter.init(alloc, &rt);
    defer hl.deinit();
    hl.setLanguage(std.testing.io, .zig, null);
    try std.testing.expect(hl.using_treesitter);

    hl.update(&buf);
    var spans: std.ArrayList(HighlightSpan) = .empty;
    defer spans.deinit(alloc);

    try hl.queryViewport(&buf, 0, buf.len(), &spans);
    try std.testing.expect(spans.items.len > 5);

    // Incremental edit and re-query
    try buf.insert(buf.len(), "\nconst y = \"ok\";", buf.len());
    hl.update(&buf);
    try hl.queryViewport(&buf, 0, buf.len(), &spans);

    var saw_string = false;
    var saw_comment = false;
    for (spans.items) |sp| {
        if (sp.group == .string) saw_string = true;
        if (sp.group == .comment) saw_comment = true;
    }
    try std.testing.expect(saw_string);
    try std.testing.expect(saw_comment);
}

test "Tree-sitter native Go grammar parses and highlights Buffer" {
    const alloc = std.testing.allocator;
    var rt = TsRuntime.load() orelse return;
    defer rt.deinit();

    var buf = try Buffer.initFromSlice(alloc,
        \\package main
        \\
        \\import "fmt"
        \\
        \\// greet prints a message.
        \\func main() {
        \\    fmt.Println("hello go")
        \\}
    );
    defer buf.deinit();

    var hl = Highlighter.init(alloc, &rt);
    defer hl.deinit();
    hl.setLanguage(std.testing.io, .go, null);
    try std.testing.expect(hl.using_treesitter);

    hl.update(&buf);
    var spans: std.ArrayList(HighlightSpan) = .empty;
    defer spans.deinit(alloc);
    try hl.queryViewport(&buf, 0, buf.len(), &spans);
    try std.testing.expect(spans.items.len > 5);

    var saw_kw = false;
    var saw_str = false;
    var saw_comment = false;
    for (spans.items) |sp| {
        if (sp.group == .keyword) saw_kw = true;
        if (sp.group == .string) saw_str = true;
        if (sp.group == .comment) saw_comment = true;
    }
    try std.testing.expect(saw_kw);
    try std.testing.expect(saw_str);
    try std.testing.expect(saw_comment);
}
