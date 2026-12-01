const std = @import("std");
const Allocator = std.mem.Allocator;

// =============================================================================
// Exact C ABI matching `vendor/fff/fff.h` (dmtrKovalenko/fff v0.11.0)
// =============================================================================

pub const FFF_CREATE_OPTIONS_VERSION: u32 = 2;

pub const FffResult = extern struct {
    success: bool,
    @"error": ?[*:0]u8,
    handle: ?*anyopaque,
    int_value: i64,
};

pub const FffCreateOptions = extern struct {
    version: u32 = FFF_CREATE_OPTIONS_VERSION,
    base_path: [*:0]const u8,
    frecency_db_path: ?[*:0]const u8 = null,
    history_db_path: ?[*:0]const u8 = null,
    enable_mmap_cache: bool = true,
    enable_content_indexing: bool = true,
    watch: bool = true,
    ai_mode: bool = false,
    log_file_path: ?[*:0]const u8 = null,
    log_level: ?[*:0]const u8 = null,
    cache_budget_max_files: u64 = 0,
    cache_budget_max_bytes: u64 = 0,
    cache_budget_max_file_size: u64 = 0,
    enable_fs_root_scanning: bool = false,
    enable_home_dir_scanning: bool = false,
    follow_symlinks: bool = false,
};

pub const FffFileItem = extern struct {
    relative_path: ?[*:0]u8,
    file_name: ?[*:0]u8,
    git_status: ?[*:0]u8,
    size: u64,
    modified: u64,
    access_frecency_score: i64,
    modification_frecency_score: i64,
    total_frecency_score: i64,
    is_binary: bool,
};

pub const FffScore = extern struct {
    total: i32,
    base_score: i32,
    filename_bonus: i32,
    special_filename_bonus: i32,
    frecency_boost: i32,
    distance_penalty: i32,
    current_file_penalty: i32,
    combo_match_boost: i32,
    path_alignment_bonus: i32,
    exact_match: bool,
    match_type: ?[*:0]u8,
};

pub const FffLocation = extern struct {
    tag: u8,
    line: i32,
    col: i32,
    end_line: i32,
    end_col: i32,
};

pub const FffSearchResult = extern struct {
    items: ?[*]FffFileItem,
    scores: ?[*]FffScore,
    count: u32,
    total_matched: u32,
    total_files: u32,
    location: FffLocation,
};

pub const FffMatchRange = extern struct {
    start: u32,
    end: u32,
};

pub const FffGrepMatch = extern struct {
    relative_path: ?[*:0]u8,
    file_name: ?[*:0]u8,
    git_status: ?[*:0]u8,
    line_content: ?[*:0]u8,
    match_ranges: ?[*]FffMatchRange,
    context_before: ?[*]?[*:0]u8,
    context_after: ?[*]?[*:0]u8,
    size: u64,
    modified: u64,
    total_frecency_score: i64,
    access_frecency_score: i64,
    modification_frecency_score: i64,
    line_number: u64,
    byte_offset: u64,
    col: u32,
    match_ranges_count: u32,
    context_before_count: u32,
    context_after_count: u32,
    fuzzy_score: u16,
    has_fuzzy_score: bool,
    is_binary: bool,
    is_definition: bool,
};

pub const FffGrepResult = extern struct {
    items: ?[*]FffGrepMatch,
    count: u32,
    total_matched: u32,
    total_files_searched: u32,
    total_files: u32,
    filtered_file_count: u32,
    next_file_offset: u32,
    regex_fallback_error: ?[*:0]u8,
};

const FffLib = struct {
    lib: std.DynLib,
    create_instance_with: *const fn (*const FffCreateOptions) callconv(.c) ?*FffResult,
    destroy: *const fn (?*anyopaque) callconv(.c) void,
    search: *const fn (?*anyopaque, [*:0]const u8, ?[*:0]const u8, u32, u32, u32, i32, u32) callconv(.c) ?*FffResult,
    live_grep: *const fn (?*anyopaque, [*:0]const u8, u8, u64, u32, bool, u32, u32, u64, u32, u32, u8) callconv(.c) ?*FffResult,
    wait_for_scan: *const fn (?*anyopaque, u64) callconv(.c) ?*FffResult,
    is_scanning: *const fn (?*anyopaque) callconv(.c) bool,
    track_query: *const fn (?*anyopaque, [*:0]const u8, [*:0]const u8) callconv(.c) ?*FffResult,
    free_result: *const fn (?*FffResult) callconv(.c) void,
    free_search_result: *const fn (?*FffSearchResult) callconv(.c) void,
    free_grep_result: *const fn (?*FffGrepResult) callconv(.c) void,

    fn load(io: std.Io, allocator: Allocator) ?FffLib {
        var candidates: std.ArrayList([]const u8) = .empty;
        defer candidates.deinit(allocator);
        var owned_paths: std.ArrayList([]u8) = .empty;
        defer {
            for (owned_paths.items) |p| allocator.free(p);
            owned_paths.deinit(allocator);
        }

        // 1. Check relative to executable (`zig-out/lib/libfff_c.so`, `../lib/libfff_c.so`, etc.)
        if (std.process.executableDirPathAlloc(io, allocator)) |exe_dir| {
            defer allocator.free(exe_dir);
            const rels = [_][]const u8{
                "libfff_c.so",
                "../lib/libfff_c.so",
                "../../vendor/fff/libfff_c.so",
            };
            for (rels) |rel| {
                if (std.fs.path.join(allocator, &.{ exe_dir, rel })) |joined| {
                    owned_paths.append(allocator, joined) catch {};
                    candidates.append(allocator, joined) catch {};
                } else |_| {}
            }
        } else |_| {}

        // 2. Check workspace vendor path and system library paths
        const static_candidates = [_][]const u8{
            "./vendor/fff/libfff_c.so",
            "./zig-out/lib/libfff_c.so",
            "libfff_c.so",
            "/usr/local/lib/libfff_c.so",
            "/usr/lib64/libfff_c.so",
            "/usr/lib/libfff_c.so",
        };
        for (static_candidates) |c| {
            candidates.append(allocator, c) catch {};
        }

        var dlib: ?std.DynLib = null;
        for (candidates.items) |path| {
            if (std.DynLib.open(path)) |opened| {
                dlib = opened;
                break;
            } else |_| {}
        }
        var lib = dlib orelse return null;

        return .{
            .lib = lib,
            .create_instance_with = lib.lookup(*const fn (*const FffCreateOptions) callconv(.c) ?*FffResult, "fff_create_instance_with") orelse return null,
            .destroy = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "fff_destroy") orelse return null,
            .search = lib.lookup(*const fn (?*anyopaque, [*:0]const u8, ?[*:0]const u8, u32, u32, u32, i32, u32) callconv(.c) ?*FffResult, "fff_search") orelse return null,
            .live_grep = lib.lookup(*const fn (?*anyopaque, [*:0]const u8, u8, u64, u32, bool, u32, u32, u64, u32, u32, u8) callconv(.c) ?*FffResult, "fff_live_grep") orelse return null,
            .wait_for_scan = lib.lookup(*const fn (?*anyopaque, u64) callconv(.c) ?*FffResult, "fff_wait_for_scan") orelse return null,
            .is_scanning = lib.lookup(*const fn (?*anyopaque) callconv(.c) bool, "fff_is_scanning") orelse return null,
            .track_query = lib.lookup(*const fn (?*anyopaque, [*:0]const u8, [*:0]const u8) callconv(.c) ?*FffResult, "fff_track_query") orelse return null,
            .free_result = lib.lookup(*const fn (?*FffResult) callconv(.c) void, "fff_free_result") orelse return null,
            .free_search_result = lib.lookup(*const fn (?*FffSearchResult) callconv(.c) void, "fff_free_search_result") orelse return null,
            .free_grep_result = lib.lookup(*const fn (?*FffGrepResult) callconv(.c) void, "fff_free_grep_result") orelse return null,
        };
    }

    fn deinit(self: *FffLib) void {
        self.lib.close();
    }
};

// =============================================================================
// High-Level Zig Wrapper for `fff` (+ Automatic Fallback Index)
// =============================================================================

pub const FileMatch = struct {
    relative_path: []u8,
    git_status: [2]u8 = .{ ' ', ' ' },
    score: i32 = 0,
    frecency: i64 = 0,
};

pub const SearchResponse = struct {
    items: std.ArrayList(FileMatch) = .empty,
    total_matched: u32 = 0,
    total_files: u32 = 0,
    jump_line: ?u32 = null,
    jump_col: ?u32 = null,

    pub fn clear(self: *SearchResponse, allocator: Allocator) void {
        for (self.items.items) |it| allocator.free(it.relative_path);
        self.items.clearRetainingCapacity();
        self.total_matched = 0;
        self.total_files = 0;
        self.jump_line = null;
        self.jump_col = null;
    }

    pub fn deinit(self: *SearchResponse, allocator: Allocator) void {
        self.clear(allocator);
        self.items.deinit(allocator);
    }
};

pub const GrepHit = struct {
    relative_path: []u8,
    line_number: u32,
    col: u32,
    line_content: []u8,
};

pub const GrepResponse = struct {
    items: std.ArrayList(GrepHit) = .empty,
    total_matched: u32 = 0,

    pub fn clear(self: *GrepResponse, allocator: Allocator) void {
        for (self.items.items) |it| {
            allocator.free(it.relative_path);
            allocator.free(it.line_content);
        }
        self.items.clearRetainingCapacity();
        self.total_matched = 0;
    }

    pub fn deinit(self: *GrepResponse, allocator: Allocator) void {
        self.clear(allocator);
        self.items.deinit(allocator);
    }
};

pub const FffFinder = struct {
    allocator: Allocator,
    io: std.Io,
    lib: ?FffLib = null,
    handle: ?*anyopaque = null,
    base_path: []u8,
    using_fff: bool = false,

    // Fallback in-memory file index when libfff_c.so is unavailable
    fallback_files: std.ArrayList([]u8) = .empty,

    pub fn init(allocator: Allocator, io: std.Io, base_path: []const u8) !FffFinder {
        var self = FffFinder{
            .allocator = allocator,
            .io = io,
            .base_path = try allocator.dupe(u8, base_path),
        };

        if (FffLib.load(io, allocator)) |fff_lib| {
            self.lib = fff_lib;
            const path_z = try allocator.dupeZ(u8, base_path);
            defer allocator.free(path_z);

            const opts = FffCreateOptions{
                .version = FFF_CREATE_OPTIONS_VERSION,
                .base_path = path_z.ptr,
                .enable_mmap_cache = true,
                .enable_content_indexing = true,
                .watch = true,
                .ai_mode = false,
            };

            if (fff_lib.create_instance_with(&opts)) |res| {
                defer fff_lib.free_result(res);
                if (res.success and res.handle != null) {
                    self.handle = res.handle;
                    self.using_fff = true;
                    // Brief initial wait so small/medium repos are ready immediately
                    if (fff_lib.wait_for_scan(res.handle, 250)) |wres| {
                        fff_lib.free_result(wres);
                    }
                    return self;
                }
            }
        }

        // Fallback: index workspace in pure Zig if libfff_c.so couldn't load
        self.buildFallbackIndex() catch {};
        return self;
    }

    pub fn deinit(self: *FffFinder) void {
        if (self.handle) |h| {
            if (self.lib) |lib| lib.destroy(h);
        }
        if (self.lib) |*lib| lib.deinit();
        for (self.fallback_files.items) |f| self.allocator.free(f);
        self.fallback_files.deinit(self.allocator);
        self.allocator.free(self.base_path);
    }

    pub fn searchFiles(
        self: *FffFinder,
        query: []const u8,
        current_file: ?[]const u8,
        limit: u32,
        out: *SearchResponse,
    ) !void {
        out.clear(self.allocator);

        if (self.using_fff) {
            const lib = self.lib.?;
            const handle = self.handle.?;
            const query_z = try self.allocator.dupeZ(u8, query);
            defer self.allocator.free(query_z);
            const cur_z: ?[:0]u8 = if (current_file) |cf| try self.allocator.dupeZ(u8, cf) else null;
            defer if (cur_z) |cz| self.allocator.free(cz);

            const res = lib.search(
                handle,
                query_z.ptr,
                if (cur_z) |cz| cz.ptr else null,
                0, // auto threads
                0, // page 0
                limit,
                100, // default combo boost
                3, // min combo count
            ) orelse return;
            defer lib.free_result(res);

            if (!res.success or res.handle == null) return;
            const sr: *FffSearchResult = @ptrCast(@alignCast(res.handle.?));
            defer lib.free_search_result(sr);

            out.total_matched = sr.total_matched;
            out.total_files = sr.total_files;
            if (sr.location.tag >= 1 and sr.location.line > 0) {
                out.jump_line = @intCast(sr.location.line);
            }
            if (sr.location.tag >= 2 and sr.location.col > 0) {
                out.jump_col = @intCast(sr.location.col);
            }

            if (sr.items) |items| {
                const count = @min(sr.count, limit);
                for (0..count) |i| {
                    const it = items[i];
                    const rel_ptr = it.relative_path orelse continue;
                    const rel = std.mem.span(rel_ptr);
                    var gs: [2]u8 = .{ ' ', ' ' };
                    if (it.git_status) |gptr| {
                        const gslice = std.mem.span(gptr);
                        if (std.mem.eql(u8, gslice, "modified") or std.mem.eql(u8, gslice, "M")) {
                            gs = .{ 'M', ' ' };
                        } else if (std.mem.eql(u8, gslice, "untracked") or std.mem.eql(u8, gslice, "??")) {
                            gs = .{ '?', '?' };
                        } else if (std.mem.eql(u8, gslice, "staged") or std.mem.eql(u8, gslice, "added") or std.mem.eql(u8, gslice, "A")) {
                            gs = .{ 'A', ' ' };
                        } else if (std.mem.eql(u8, gslice, "deleted") or std.mem.eql(u8, gslice, "D")) {
                            gs = .{ 'D', ' ' };
                        } else if (std.mem.eql(u8, gslice, "renamed") or std.mem.eql(u8, gslice, "R")) {
                            gs = .{ 'R', ' ' };
                        }
                    }
                    const score = if (sr.scores) |sc| sc[i].total else 0;
                    try out.items.append(self.allocator, .{
                        .relative_path = try self.allocator.dupe(u8, rel),
                        .git_status = gs,
                        .score = score,
                        .frecency = it.total_frecency_score,
                    });
                }
            }
            return;
        }

        // Pure-Zig fuzzy fallback
        out.total_files = @intCast(self.fallback_files.items.len);
        const Scored = struct { idx: usize, score: i32 };
        var scored: std.ArrayList(Scored) = .empty;
        defer scored.deinit(self.allocator);

        for (self.fallback_files.items, 0..) |path, idx| {
            if (fuzzyScore(query, path)) |sc| {
                try scored.append(self.allocator, .{ .idx = idx, .score = sc });
            }
        }
        std.mem.sort(Scored, scored.items, {}, struct {
            fn lessThan(_: void, a: Scored, b: Scored) bool {
                return a.score > b.score;
            }
        }.lessThan);

        out.total_matched = @intCast(scored.items.len);
        const count = @min(scored.items.len, limit);
        for (0..count) |i| {
            const s = scored.items[i];
            try out.items.append(self.allocator, .{
                .relative_path = try self.allocator.dupe(u8, self.fallback_files.items[s.idx]),
                .score = s.score,
            });
        }
    }

    pub fn liveGrep(self: *FffFinder, query: []const u8, limit: u32, out: *GrepResponse) !void {
        out.clear(self.allocator);
        if (query.len == 0) return;

        if (self.using_fff) {
            const lib = self.lib.?;
            const handle = self.handle.?;
            const query_z = try self.allocator.dupeZ(u8, query);
            defer self.allocator.free(query_z);

            const res = lib.live_grep(
                handle,
                query_z.ptr,
                0, // plain text SIMD mode
                10 * 1024 * 1024, // 10MB max file size
                50, // max matches per file
                true, // smart_case
                0, // file_offset
                limit,
                200, // 200ms time budget
                0,
                0,
                0,
            ) orelse return;
            defer lib.free_result(res);

            if (!res.success or res.handle == null) return;
            const gr: *FffGrepResult = @ptrCast(@alignCast(res.handle.?));
            defer lib.free_grep_result(gr);

            out.total_matched = gr.total_matched;
            if (gr.items) |items| {
                const count = @min(gr.count, limit);
                for (0..count) |i| {
                    const m = items[i];
                    const path = if (m.relative_path) |p| std.mem.span(p) else continue;
                    const content = if (m.line_content) |c| std.mem.span(c) else "";
                    try out.items.append(self.allocator, .{
                        .relative_path = try self.allocator.dupe(u8, path),
                        .line_number = @intCast(@max(m.line_number, 1)),
                        .col = m.col + 1,
                        .line_content = try self.allocator.dupe(u8, std.mem.trimEnd(u8, content, "\r\n")),
                    });
                }
            }
            return;
        }

        // Fallback grep across indexed files
        for (self.fallback_files.items) |rel_path| {
            if (out.items.items.len >= limit) break;
            const content = std.Io.Dir.cwd().readFileAlloc(self.io, rel_path, self.allocator, .limited(2 * 1024 * 1024)) catch continue;
            defer self.allocator.free(content);
            var line_no: u32 = 1;
            var it = std.mem.splitScalar(u8, content, '\n');
            while (it.next()) |line| : (line_no += 1) {
                if (indexOfIgnoreCase(line, query)) |col| {
                    try out.items.append(self.allocator, .{
                        .relative_path = try self.allocator.dupe(u8, rel_path),
                        .line_number = line_no,
                        .col = @intCast(col + 1),
                        .line_content = try self.allocator.dupe(u8, std.mem.trimEnd(u8, line, "\r")),
                    });
                    if (out.items.items.len >= limit) break;
                }
            }
        }
        out.total_matched = @intCast(out.items.items.len);
    }

    pub fn trackQuery(self: *FffFinder, query: []const u8, file_path: []const u8) void {
        if (!self.using_fff) return;
        const lib = self.lib.?;
        const handle = self.handle.?;
        const qz = self.allocator.dupeZ(u8, query) catch return;
        defer self.allocator.free(qz);
        const pz = self.allocator.dupeZ(u8, file_path) catch return;
        defer self.allocator.free(pz);
        if (lib.track_query(handle, qz.ptr, pz.ptr)) |res| {
            lib.free_result(res);
        }
    }

    fn buildFallbackIndex(self: *FffFinder) !void {
        var dir = try std.Io.Dir.cwd().openDir(self.io, self.base_path, .{ .iterate = true });
        defer dir.close(self.io);
        var walker = try dir.walk(self.allocator);
        defer walker.deinit();

        while (try walker.next(self.io)) |entry| {
            if (entry.kind != .file) continue;
            if (std.mem.startsWith(u8, entry.path, ".git/") or
                std.mem.startsWith(u8, entry.path, "zig-out/") or
                std.mem.startsWith(u8, entry.path, ".zig-cache/") or
                std.mem.startsWith(u8, entry.path, "node_modules/") or
                std.mem.startsWith(u8, entry.path, "target/")) continue;
            try self.fallback_files.append(self.allocator, try self.allocator.dupe(u8, entry.path));
            if (self.fallback_files.items.len >= 50000) break;
        }
    }
};

pub fn fuzzyScore(query: []const u8, candidate: []const u8) ?i32 {
    if (query.len == 0) return 100 - @as(i32, @intCast(@min(candidate.len, 90)));
    var qi: usize = 0;
    var score: i32 = 0;
    var prev_match: ?usize = null;
    for (candidate, 0..) |c, ci| {
        if (qi >= query.len) break;
        if (std.ascii.toLower(c) == std.ascii.toLower(query[qi])) {
            score += 10;
            if (c == query[qi]) score += 2; // exact case bonus
            if (prev_match) |pm| {
                if (pm + 1 == ci) score += 15; // consecutive match bonus
            }
            if (ci == 0 or candidate[ci - 1] == '/' or candidate[ci - 1] == '_' or candidate[ci - 1] == '-' or candidate[ci - 1] == '.') {
                score += 12; // boundary bonus
            }
            prev_match = ci;
            qi += 1;
        }
    }
    if (qi < query.len) return null;
    score -= @as(i32, @intCast(@min(candidate.len, 200)));
    return score;
}

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var ok = true;
        for (0..needle.len) |j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(needle[j])) {
                ok = false;
                break;
            }
        }
        if (ok) return i;
    }
    return null;
}

// =============================================================================
// Unit Tests
// =============================================================================

test "FffFinder initializes libfff_c.so and finds project files" {
    const alloc = std.testing.allocator;
    var finder = try FffFinder.init(alloc, std.testing.io, ".");
    defer finder.deinit();

    // Verify we actually loaded real libfff_c.so from vendor/fff/libfff_c.so
    try std.testing.expect(finder.using_fff);

    var resp = SearchResponse{};
    defer resp.deinit(alloc);
    try finder.searchFiles("buffer.zig", null, 20, &resp);
    try std.testing.expect(resp.items.items.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, resp.items.items[0].relative_path, "buffer.zig") != null);
}
