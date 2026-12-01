const std = @import("std");
const Allocator = std.mem.Allocator;
const Buffer = @import("buffer.zig").Buffer;
const Rgb = @import("renderer.zig").Rgb;

pub fn mixRgb(fg: Rgb, bg: Rgb, weight_num: u16, weight_den: u16) Rgb {
    const inv = weight_den - weight_num;
    return .{
        .r = @intCast((@as(u16, fg.r) * weight_num + @as(u16, bg.r) * inv) / weight_den),
        .g = @intCast((@as(u16, fg.g) * weight_num + @as(u16, bg.g) * inv) / weight_den),
        .b = @intCast((@as(u16, fg.b) * weight_num + @as(u16, bg.b) * inv) / weight_den),
    };
}

pub const LineMark = enum(u8) {
    none,
    added,
    modified,
    deleted_below,
    deleted_top,
    staged_added,
    staged_modified,
    staged_deleted,
    conflict_marker_ours,
    conflict_ours,
    conflict_base,
    conflict_sep,
    conflict_theirs,
    conflict_marker_theirs,
};

pub const Hunk = struct {
    old_start: usize, // 0-based line in base
    old_count: usize,
    new_start: usize, // 0-based line in live buffer
    new_count: usize,
};

pub const ConflictChoice = enum {
    ours,
    theirs,
    both,
    base,
    none,
};

pub const ConflictBlock = struct {
    start_line: usize, // `<<<<<<< ...`
    base_line: ?usize, // optional `||||||| ...` (diff3)
    sep_line: usize, // `=======`
    end_line: usize, // `>>>>>>> ...`
    ours_label: [64]u8 = undefined,
    ours_label_len: usize = 0,
    theirs_label: [64]u8 = undefined,
    theirs_label_len: usize = 0,

    pub fn oursName(self: *const ConflictBlock) []const u8 {
        if (self.ours_label_len == 0) return "OURS";
        return self.ours_label[0..self.ours_label_len];
    }

    pub fn theirsName(self: *const ConflictBlock) []const u8 {
        if (self.theirs_label_len == 0) return "THEIRS";
        return self.theirs_label[0..self.theirs_label_len];
    }

    pub fn containsLine(self: *const ConflictBlock, line: usize) bool {
        return line >= self.start_line and line <= self.end_line;
    }
};

pub const FileGitState = enum {
    not_in_repo,
    committed,
    staged,
    modified,
    staged_and_modified,
    untracked,
    conflict,
    deleted,

    pub fn badge(self: FileGitState) []const u8 {
        return switch (self) {
            .not_in_repo => "",
            .committed => "COMMITTED",
            .staged => "STAGED",
            .modified => "MODIFIED",
            .staged_and_modified => "STAGED+MOD",
            .untracked => "UNTRACKED",
            .conflict => "CONFLICT",
            .deleted => "DELETED",
        };
    }
};

pub const StatusEntry = struct {
    index_status: u8,
    worktree_status: u8,
    rel_path: []u8,
    abs_path: []u8,

    pub fn isConflict(self: StatusEntry) bool {
        const x = self.index_status;
        const y = self.worktree_status;
        return x == 'U' or y == 'U' or (x == 'A' and y == 'A') or (x == 'D' and y == 'D');
    }

    pub fn isStaged(self: StatusEntry) bool {
        return self.index_status != ' ' and self.index_status != '?' and !self.isConflict();
    }

    pub fn isUnstaged(self: StatusEntry) bool {
        return self.worktree_status != ' ' and self.worktree_status != '?' and !self.isConflict();
    }

    pub fn fileState(self: StatusEntry) FileGitState {
        if (self.isConflict()) return .conflict;
        if (self.index_status == '?' and self.worktree_status == '?') return .untracked;
        if (self.isStaged() and self.isUnstaged()) return .staged_and_modified;
        if (self.isStaged()) return .staged;
        if (self.worktree_status == 'D') return .deleted;
        if (self.isUnstaged()) return .modified;
        return .committed;
    }

    pub fn statusBadge(self: StatusEntry) [2]u8 {
        return .{ self.index_status, self.worktree_status };
    }
};

pub const BranchEntry = struct {
    name: []u8,
    short_hash: []u8,
    subject: []u8,
    is_current: bool,
};

pub const LogEntry = struct {
    hash: []u8,
    subject: []u8,
    author: []u8,
    rel_date: []u8,
};

pub const GitRepo = struct {
    allocator: Allocator,
    io: std.Io,
    repo_root: ?[]u8 = null,
    branch: []u8,
    ahead: u32 = 0,
    behind: u32 = 0,
    in_merge: bool = false,
    in_rebase: bool = false,

    status_entries: std.ArrayList(StatusEntry) = .empty,
    branches: std.ArrayList(BranchEntry) = .empty,
    commits: std.ArrayList(LogEntry) = .empty,

    pub fn init(allocator: Allocator, io: std.Io, start_dir: []const u8) !GitRepo {
        const root = try findGitRoot(allocator, io, start_dir);
        var repo = GitRepo{
            .allocator = allocator,
            .io = io,
            .repo_root = root,
            .branch = try allocator.dupe(u8, ""),
        };
        if (repo.repo_root != null) {
            repo.refreshStatus();
        }
        return repo;
    }

    pub fn deinit(self: *GitRepo) void {
        self.clearStatus();
        self.status_entries.deinit(self.allocator);
        self.clearBranches();
        self.branches.deinit(self.allocator);
        self.clearLog();
        self.commits.deinit(self.allocator);
        self.allocator.free(self.branch);
        if (self.repo_root) |r| self.allocator.free(r);
    }

    pub fn isRepo(self: *const GitRepo) bool {
        return self.repo_root != null;
    }

    fn clearStatus(self: *GitRepo) void {
        for (self.status_entries.items) |e| {
            self.allocator.free(e.rel_path);
            self.allocator.free(e.abs_path);
        }
        self.status_entries.clearRetainingCapacity();
    }

    fn clearBranches(self: *GitRepo) void {
        for (self.branches.items) |b| {
            self.allocator.free(b.name);
            self.allocator.free(b.short_hash);
            self.allocator.free(b.subject);
        }
        self.branches.clearRetainingCapacity();
    }

    fn clearLog(self: *GitRepo) void {
        for (self.commits.items) |c| {
            self.allocator.free(c.hash);
            self.allocator.free(c.subject);
            self.allocator.free(c.author);
            self.allocator.free(c.rel_date);
        }
        self.commits.clearRetainingCapacity();
    }

    pub fn relativePath(self: *const GitRepo, abs_path: []const u8) ?[]const u8 {
        const root = self.repo_root orelse return null;
        if (std.mem.startsWith(u8, abs_path, root)) {
            if (abs_path.len > root.len and abs_path[root.len] == '/') {
                return abs_path[root.len + 1 ..];
            }
        }
        return null;
    }

    pub fn fileState(self: *const GitRepo, abs_path: ?[]const u8) FileGitState {
        const ap = abs_path orelse return .not_in_repo;
        if (self.relativePath(ap) == null) return .not_in_repo;
        for (self.status_entries.items) |e| {
            if (std.mem.eql(u8, e.abs_path, ap)) return e.fileState();
        }
        return .committed;
    }

    pub fn stagedCount(self: *const GitRepo) usize {
        var n: usize = 0;
        for (self.status_entries.items) |e| {
            if (e.isStaged()) n += 1;
        }
        return n;
    }

    pub fn conflictFileCount(self: *const GitRepo) usize {
        var n: usize = 0;
        for (self.status_entries.items) |e| {
            if (e.isConflict()) n += 1;
        }
        return n;
    }

    fn runGit(self: *const GitRepo, argv: []const []const u8) ?std.process.RunResult {
        const root = self.repo_root orelse return null;
        var full_argv: [24][]const u8 = undefined;
        if (argv.len + 3 > full_argv.len) return null;
        full_argv[0] = "git";
        full_argv[1] = "-C";
        full_argv[2] = root;
        for (argv, 0..) |a, i| full_argv[3 + i] = a;

        return std.process.run(self.allocator, self.io, .{
            .argv = full_argv[0 .. 3 + argv.len],
            .stdout_limit = .limited(4 * 1024 * 1024),
            .stderr_limit = .limited(1024 * 1024),
        }) catch null;
    }

    fn freeRun(self: *const GitRepo, res: std.process.RunResult) void {
        self.allocator.free(res.stdout);
        self.allocator.free(res.stderr);
    }

    fn succeeded(res: std.process.RunResult) bool {
        return switch (res.term) {
            .exited => |code| code == 0,
            else => false,
        };
    }

    pub fn refreshStatus(self: *GitRepo) void {
        const root = self.repo_root orelse return;
        self.in_merge = checkGitMeta(self.allocator, self.io, root, "MERGE_HEAD");
        self.in_rebase = checkGitMeta(self.allocator, self.io, root, "rebase-merge") or
            checkGitMeta(self.allocator, self.io, root, "rebase-apply");

        const res = self.runGit(&.{ "status", "--porcelain=v1", "-b", "--untracked-files=all" }) orelse return;
        defer self.freeRun(res);
        if (!succeeded(res)) return;

        self.parsePorcelainStatus(res.stdout) catch {};
    }

    pub fn parsePorcelainStatus(self: *GitRepo, output: []const u8) !void {
        const root = self.repo_root orelse return;
        self.clearStatus();
        self.ahead = 0;
        self.behind = 0;

        var lines = std.mem.splitScalar(u8, output, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) continue;

            if (std.mem.startsWith(u8, line, "## ")) {
                const hdr = line[3..];
                var bname = hdr;
                if (std.mem.startsWith(u8, bname, "No commits yet on ")) {
                    bname = bname["No commits yet on ".len..];
                } else if (std.mem.startsWith(u8, bname, "Initial commit on ")) {
                    bname = bname["Initial commit on ".len..];
                }
                if (std.mem.indexOf(u8, bname, "...")) |dots| {
                    const rest = bname[dots + 3 ..];
                    bname = bname[0..dots];
                    if (std.mem.indexOfScalar(u8, rest, '[')) |lb| {
                        const rb = std.mem.indexOfScalarPos(u8, rest, lb, ']') orelse rest.len;
                        const bracket = rest[lb + 1 .. rb];
                        if (std.mem.indexOf(u8, bracket, "ahead ")) |ai| {
                            self.ahead = parseLeadingU32(bracket[ai + 6 ..]);
                        }
                        if (std.mem.indexOf(u8, bracket, "behind ")) |bi| {
                            self.behind = parseLeadingU32(bracket[bi + 7 ..]);
                        }
                    }
                } else if (std.mem.indexOfScalar(u8, bname, ' ')) |sp| {
                    bname = bname[0..sp];
                }
                self.allocator.free(self.branch);
                self.branch = try self.allocator.dupe(u8, bname);
                continue;
            }

            if (line.len < 4) continue;
            const x = line[0];
            const y = line[1];
            var path_part = line[3..];
            // Renamed/copied format: `old -> new`
            if (std.mem.indexOf(u8, path_part, " -> ")) |arrow| {
                path_part = path_part[arrow + 4 ..];
            }
            path_part = std.mem.trim(u8, path_part, "\"");
            if (path_part.len == 0) continue;

            const rel = try self.allocator.dupe(u8, path_part);
            errdefer self.allocator.free(rel);
            const abs = try std.fs.path.join(self.allocator, &.{ root, path_part });
            errdefer self.allocator.free(abs);

            try self.status_entries.append(self.allocator, .{
                .index_status = x,
                .worktree_status = y,
                .rel_path = rel,
                .abs_path = abs,
            });
        }
    }

    pub fn refreshBranches(self: *GitRepo) void {
        if (self.repo_root == null) return;
        const res = self.runGit(&.{
            "branch",
            "--format=%(HEAD)\t%(refname:short)\t%(objectname:short)\t%(contents:subject)",
        }) orelse return;
        defer self.freeRun(res);
        if (!succeeded(res)) return;

        self.clearBranches();
        var lines = std.mem.splitScalar(u8, res.stdout, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) continue;
            var it = std.mem.splitScalar(u8, line, '\t');
            const head_s = it.next() orelse continue;
            const name_s = it.next() orelse continue;
            const hash_s = it.next() orelse "";
            const subj_s = it.next() orelse "";
            if (name_s.len == 0) continue;

            const name = self.allocator.dupe(u8, name_s) catch continue;
            const hash = self.allocator.dupe(u8, hash_s) catch {
                self.allocator.free(name);
                continue;
            };
            const subj = self.allocator.dupe(u8, subj_s) catch {
                self.allocator.free(name);
                self.allocator.free(hash);
                continue;
            };
            self.branches.append(self.allocator, .{
                .name = name,
                .short_hash = hash,
                .subject = subj,
                .is_current = (head_s.len > 0 and head_s[0] == '*'),
            }) catch {
                self.allocator.free(name);
                self.allocator.free(hash);
                self.allocator.free(subj);
                break;
            };
        }
    }

    pub fn refreshLog(self: *GitRepo) void {
        if (self.repo_root == null) return;
        const res = self.runGit(&.{
            "log",
            "-n",
            "60",
            "--pretty=format:%h\t%s\t%an\t%ar",
        }) orelse return;
        defer self.freeRun(res);
        if (!succeeded(res)) return;

        self.clearLog();
        var lines = std.mem.splitScalar(u8, res.stdout, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) continue;
            var it = std.mem.splitScalar(u8, line, '\t');
            const hash_s = it.next() orelse continue;
            const subj_s = it.next() orelse "";
            const auth_s = it.next() orelse "";
            const date_s = it.next() orelse "";

            const hash = self.allocator.dupe(u8, hash_s) catch continue;
            const subj = self.allocator.dupe(u8, subj_s) catch {
                self.allocator.free(hash);
                continue;
            };
            const auth = self.allocator.dupe(u8, auth_s) catch {
                self.allocator.free(hash);
                self.allocator.free(subj);
                continue;
            };
            const date = self.allocator.dupe(u8, date_s) catch {
                self.allocator.free(hash);
                self.allocator.free(subj);
                self.allocator.free(auth);
                continue;
            };
            self.commits.append(self.allocator, .{
                .hash = hash,
                .subject = subj,
                .author = auth,
                .rel_date = date,
            }) catch {
                self.allocator.free(hash);
                self.allocator.free(subj);
                self.allocator.free(auth);
                self.allocator.free(date);
                break;
            };
        }
    }

    /// Fetch file content at `HEAD:<rel>` (ref = "HEAD:") or staged index `:<rel>` (ref = ":").
    pub fn showFileAtRef(self: *const GitRepo, abs_path: []const u8, ref_prefix: []const u8) ?[]u8 {
        const rel = self.relativePath(abs_path) orelse return null;
        const spec = std.fmt.allocPrint(self.allocator, "{s}{s}", .{ ref_prefix, rel }) catch return null;
        defer self.allocator.free(spec);

        const res = self.runGit(&.{ "show", spec }) orelse return null;
        if (!succeeded(res)) {
            self.freeRun(res);
            return null;
        }
        self.allocator.free(res.stderr);
        return res.stdout;
    }

    pub fn stageFile(self: *GitRepo, rel_path: []const u8) bool {
        const res = self.runGit(&.{ "add", "--", rel_path }) orelse return false;
        defer self.freeRun(res);
        const ok = succeeded(res);
        self.refreshStatus();
        return ok;
    }

    pub fn unstageFile(self: *GitRepo, rel_path: []const u8) bool {
        if (self.runGit(&.{ "restore", "--staged", "--", rel_path })) |res| {
            defer self.freeRun(res);
            if (succeeded(res)) {
                self.refreshStatus();
                return true;
            }
        }
        // Fallback for initial commit / older git: `git rm --cached`
        if (self.runGit(&.{ "rm", "--cached", "--", rel_path })) |res| {
            defer self.freeRun(res);
            const ok = succeeded(res);
            self.refreshStatus();
            return ok;
        }
        return false;
    }

    pub fn discardFile(self: *GitRepo, rel_path: []const u8) bool {
        const res = self.runGit(&.{ "checkout", "--", rel_path }) orelse return false;
        defer self.freeRun(res);
        const ok = succeeded(res);
        self.refreshStatus();
        return ok;
    }

    pub fn commit(self: *GitRepo, message: []const u8, out_msg: []u8) struct { ok: bool, text: []const u8 } {
        const res = self.runGit(&.{ "commit", "-m", message }) orelse
            return .{ .ok = false, .text = "git commit failed to spawn" };
        defer self.freeRun(res);
        const ok = succeeded(res);
        self.refreshStatus();
        const src = if (ok) res.stdout else (if (res.stderr.len > 0) res.stderr else res.stdout);
        var first_line: []const u8 = if (ok) "Committed" else "git commit failed";
        var it = std.mem.splitScalar(u8, src, '\n');
        while (it.next()) |raw| {
            const t = std.mem.trim(u8, raw, " \t\r");
            if (t.len > 0) {
                first_line = t;
                break;
            }
        }
        const n = @min(first_line.len, out_msg.len);
        @memcpy(out_msg[0..n], first_line[0..n]);
        return .{ .ok = ok, .text = out_msg[0..n] };
    }

    pub fn switchBranch(self: *GitRepo, branch_name: []const u8, out_msg: []u8) struct { ok: bool, text: []const u8 } {
        const res = self.runGit(&.{ "checkout", branch_name }) orelse
            return .{ .ok = false, .text = "git checkout failed to spawn" };
        defer self.freeRun(res);
        const ok = succeeded(res);
        self.refreshStatus();
        const src = if (res.stderr.len > 0) res.stderr else res.stdout;
        var first_line: []const u8 = if (ok) "Switched branch" else "Branch switch failed";
        var it = std.mem.splitScalar(u8, src, '\n');
        while (it.next()) |raw| {
            const t = std.mem.trim(u8, raw, " \t\r");
            if (t.len > 0) {
                first_line = t;
                break;
            }
        }
        const n = @min(first_line.len, out_msg.len);
        @memcpy(out_msg[0..n], first_line[0..n]);
        return .{ .ok = ok, .text = out_msg[0..n] };
    }

    pub fn blameLine(self: *const GitRepo, abs_path: []const u8, line_1: usize, out_buf: []u8) ?[]const u8 {
        const rel = self.relativePath(abs_path) orelse return null;
        var range_buf: [48]u8 = undefined;
        const range = std.fmt.bufPrint(&range_buf, "{d},{d}", .{ line_1, line_1 }) catch return null;

        const res = self.runGit(&.{ "blame", "-L", range, "--porcelain", "--", rel }) orelse return null;
        defer self.freeRun(res);
        if (!succeeded(res)) return null;

        var hash: []const u8 = "";
        var author: []const u8 = "";
        var summary: []const u8 = "";
        var lines = std.mem.splitScalar(u8, res.stdout, '\n');
        if (lines.next()) |first| {
            if (first.len >= 8) hash = first[0..8];
        }
        while (lines.next()) |raw| {
            const l = std.mem.trimEnd(u8, raw, "\r");
            if (std.mem.startsWith(u8, l, "author ")) {
                author = l["author ".len..];
            } else if (std.mem.startsWith(u8, l, "summary ")) {
                summary = l["summary ".len..];
            }
        }
        if (hash.len == 0) return null;
        if (std.mem.eql(u8, hash, "00000000")) {
            return std.fmt.bufPrint(out_buf, "Not Committed Yet", .{}) catch null;
        }
        return std.fmt.bufPrint(out_buf, "{s} · {s}: {s}", .{ hash, author, summary }) catch null;
    }

    pub fn showCommitSummary(self: *const GitRepo, hash: []const u8) ?[]u8 {
        const res = self.runGit(&.{ "show", "--stat", "--no-color", hash }) orelse return null;
        if (!succeeded(res)) {
            self.freeRun(res);
            return null;
        }
        self.allocator.free(res.stderr);
        // Trim to a clean hover popup size (max 24 lines)
        var end: usize = 0;
        var line_count: usize = 0;
        for (res.stdout, 0..) |b, i| {
            if (b == '\n') {
                line_count += 1;
                if (line_count >= 24) {
                    end = i;
                    break;
                }
            }
            end = i + 1;
        }
        const trimmed = self.allocator.dupe(u8, res.stdout[0..end]) catch {
            self.allocator.free(res.stdout);
            return null;
        };
        self.allocator.free(res.stdout);
        return trimmed;
    }
};

fn parseLeadingU32(s: []const u8) u32 {
    var v: u32 = 0;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) break;
        v = v * 10 + (c - '0');
    }
    return v;
}

fn checkGitMeta(allocator: Allocator, io: std.Io, root: []const u8, name: []const u8) bool {
    const p = std.fs.path.join(allocator, &.{ root, ".git", name }) catch return false;
    defer allocator.free(p);
    std.Io.Dir.cwd().access(io, p, .{}) catch return false;
    return true;
}

fn findGitRoot(allocator: Allocator, io: std.Io, start_dir: []const u8) !?[]u8 {
    var cur: []const u8 = start_dir;
    while (true) {
        const git_path = try std.fs.path.join(allocator, &.{ cur, ".git" });
        defer allocator.free(git_path);
        if (std.Io.Dir.cwd().access(io, git_path, .{})) |_| {
            return try allocator.dupe(u8, cur);
        } else |_| {}

        const parent = std.fs.path.dirname(cur) orelse break;
        if (std.mem.eql(u8, parent, cur)) break;
        cur = parent;
    }
    return null;
}

// =============================================================================
// Interactive Merge Conflict Detection & Resolution (2-way & diff3)
// =============================================================================

pub fn findConflicts(allocator: Allocator, buf: *const Buffer, out: *std.ArrayList(ConflictBlock)) !void {
    out.clearRetainingCapacity();
    const total_lines = buf.lineCount();
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(allocator);

    var open_start: ?usize = null;
    var open_base: ?usize = null;
    var open_sep: ?usize = null;
    var ours_lbl: [64]u8 = undefined;
    var ours_len: usize = 0;

    for (0..total_lines) |row| {
        const line = try buf.lineSlice(row, &scratch);
        if (std.mem.startsWith(u8, line, "<<<<<<<")) {
            open_start = row;
            open_base = null;
            open_sep = null;
            const lbl = std.mem.trim(u8, line[7..], " \t\r");
            ours_len = @min(lbl.len, ours_lbl.len);
            @memcpy(ours_lbl[0..ours_len], lbl[0..ours_len]);
        } else if (open_start != null and open_sep == null and std.mem.startsWith(u8, line, "|||||||")) {
            open_base = row;
        } else if (open_start != null and open_sep == null and std.mem.eql(u8, std.mem.trimEnd(u8, line, "\r"), "=======")) {
            open_sep = row;
        } else if (open_start != null and open_sep != null and std.mem.startsWith(u8, line, ">>>>>>>")) {
            var blk = ConflictBlock{
                .start_line = open_start.?,
                .base_line = open_base,
                .sep_line = open_sep.?,
                .end_line = row,
                .ours_label = ours_lbl,
                .ours_label_len = ours_len,
            };
            const tlbl = std.mem.trim(u8, line[7..], " \t\r");
            blk.theirs_label_len = @min(tlbl.len, blk.theirs_label.len);
            @memcpy(blk.theirs_label[0..blk.theirs_label_len], tlbl[0..blk.theirs_label_len]);
            try out.append(allocator, blk);

            open_start = null;
            open_base = null;
            open_sep = null;
        }
    }
}

/// Resolve a merge conflict block inside a single undo transaction (`u` restores the full conflict!).
/// Returns the new cursor byte offset.
pub fn resolveConflict(allocator: Allocator, buf: *Buffer, blk: ConflictBlock, choice: ConflictChoice) !usize {
    const ours_start_line = blk.start_line + 1;
    const ours_end_line = blk.base_line orelse blk.sep_line; // exclusive
    const theirs_start_line = blk.sep_line + 1;
    const theirs_end_line = blk.end_line; // exclusive

    const block_start_byte = buf.lineStart(blk.start_line);
    const end_le = buf.lineEnd(blk.end_line);
    const has_trailing_nl = (end_le < buf.len());
    const block_end_byte = if (has_trailing_nl) end_le + 1 else end_le;

    var replacement: std.ArrayList(u8) = .empty;
    defer replacement.deinit(allocator);

    switch (choice) {
        .ours => try appendLinesRange(allocator, buf, ours_start_line, ours_end_line, &replacement),
        .theirs => try appendLinesRange(allocator, buf, theirs_start_line, theirs_end_line, &replacement),
        .both => {
            try appendLinesRange(allocator, buf, ours_start_line, ours_end_line, &replacement);
            try appendLinesRange(allocator, buf, theirs_start_line, theirs_end_line, &replacement);
        },
        .base => {
            if (blk.base_line) |bl| {
                try appendLinesRange(allocator, buf, bl + 1, blk.sep_line, &replacement);
            } else {
                return block_start_byte;
            }
        },
        .none => {},
    }

    // If the conflict block was at EOF without trailing '\n', strip trailing '\n' from replacement
    if (!has_trailing_nl and replacement.items.len > 0 and replacement.items[replacement.items.len - 1] == '\n') {
        replacement.items.len -= 1;
    }

    buf.beginUndoGroup();
    try buf.delete(block_start_byte, block_end_byte - block_start_byte, block_start_byte);
    if (replacement.items.len > 0) {
        try buf.insert(block_start_byte, replacement.items, block_start_byte);
    }
    return @min(block_start_byte, buf.len());
}

fn appendLinesRange(allocator: Allocator, buf: *const Buffer, start_line: usize, end_line_excl: usize, out: *std.ArrayList(u8)) !void {
    if (start_line >= end_line_excl) return;
    const s = buf.lineStart(start_line);
    const last_le = buf.lineEnd(end_line_excl - 1);
    const e = if (last_le < buf.len()) last_le + 1 else last_le;
    const chunk = try buf.copyRangeAlloc(allocator, s, e);
    defer allocator.free(chunk);
    try out.appendSlice(allocator, chunk);
    if (chunk.len > 0 and chunk[chunk.len - 1] != '\n') {
        try out.append(allocator, '\n');
    }
}

// =============================================================================
// Fast Pure-Zig Line Diff (Hash + Prefix/Suffix Trim + Myers O(ND)) & Gutter Marks
// =============================================================================

fn splitLineHashes(allocator: Allocator, text: []const u8) !std.ArrayList(u64) {
    var hashes: std.ArrayList(u64) = .empty;
    if (text.len == 0) return hashes;
    var start: usize = 0;
    for (text, 0..) |b, i| {
        if (b == '\n') {
            try hashes.append(allocator, std.hash.Wyhash.hash(0, text[start..i]));
            start = i + 1;
        }
    }
    if (start < text.len) {
        try hashes.append(allocator, std.hash.Wyhash.hash(0, text[start..]));
    }
    return hashes;
}

/// Compute exact line-level `Hunk`s from `old_text` -> `new_text` using Myers O(ND) diff.
pub fn computeLineDiff(allocator: Allocator, old_text: []const u8, new_text: []const u8, out_hunks: *std.ArrayList(Hunk)) !void {
    out_hunks.clearRetainingCapacity();
    var old_h = try splitLineHashes(allocator, old_text);
    defer old_h.deinit(allocator);
    var new_h = try splitLineHashes(allocator, new_text);
    defer new_h.deinit(allocator);

    const a = old_h.items;
    const b = new_h.items;

    // 1. Trim common prefix & suffix in O(N)
    var prefix: usize = 0;
    while (prefix < a.len and prefix < b.len and a[prefix] == b[prefix]) : (prefix += 1) {}
    var a_end = a.len;
    var b_end = b.len;
    while (a_end > prefix and b_end > prefix and a[a_end - 1] == b[b_end - 1]) {
        a_end -= 1;
        b_end -= 1;
    }

    const am = a[prefix..a_end];
    const bm = b[prefix..b_end];
    if (am.len == 0 and bm.len == 0) return;
    if (am.len == 0 or bm.len == 0) {
        try out_hunks.append(allocator, .{
            .old_start = prefix,
            .old_count = am.len,
            .new_start = prefix,
            .new_count = bm.len,
        });
        return;
    }

    // 2. Myers O(ND) forward pass on trimmed middle slice (capped at max_d = 512 for speed)
    const max_d: usize = @min(am.len + bm.len, 512);
    const v_len: usize = 2 * max_d + 1;
    const offset: isize = @intCast(max_d);

    var trace: std.ArrayList([]isize) = .empty;
    defer {
        for (trace.items) |row| allocator.free(row);
        trace.deinit(allocator);
    }

    const v = try allocator.alloc(isize, v_len);
    defer allocator.free(v);
    @memset(v, 0);

    var found_d: ?usize = null;
    var d: usize = 0;
    while (d <= max_d) : (d += 1) {
        const snap = try allocator.dupe(isize, v);
        try trace.append(allocator, snap);

        const di: isize = @intCast(d);
        var k: isize = -di;
        while (k <= di) : (k += 2) {
            const idx: usize = @intCast(k + offset);
            var x: isize = undefined;
            if (k == -di or (k != di and v[idx - 1] < v[idx + 1])) {
                x = v[idx + 1]; // insertion (down)
            } else {
                x = v[idx - 1] + 1; // deletion (right)
            }
            var y: isize = x - k;
            while (x >= 0 and y >= 0 and @as(usize, @intCast(x)) < am.len and @as(usize, @intCast(y)) < bm.len and
                am[@intCast(x)] == bm[@intCast(y)])
            {
                x += 1;
                y += 1;
            }
            v[idx] = x;
            if (@as(usize, @intCast(x)) >= am.len and @as(usize, @intCast(y)) >= bm.len) {
                found_d = d;
                break;
            }
        }
        if (found_d != null) break;
    }

    if (found_d == null) {
        // Huge diff fallback: treat trimmed middle as one modified hunk
        try out_hunks.append(allocator, .{
            .old_start = prefix,
            .old_count = am.len,
            .new_start = prefix,
            .new_count = bm.len,
        });
        return;
    }

    // 3. Backtrack edit script (0 = equal, 1 = delete from old, 2 = insert into new)
    const Op = enum(u8) { eq, del, ins };
    var ops: std.ArrayList(Op) = .empty;
    defer ops.deinit(allocator);

    var x: isize = @intCast(am.len);
    var y: isize = @intCast(bm.len);
    var step: usize = found_d.?;
    while (step > 0) : (step -= 1) {
        const prev_v = trace.items[step];
        const k = x - y;
        const si: isize = @intCast(step);
        const kidx: usize = @intCast(k + offset);
        const prev_k: isize = if (k == -si or (k != si and prev_v[kidx - 1] < prev_v[kidx + 1]))
            k + 1
        else
            k - 1;
        const prev_x = prev_v[@intCast(prev_k + offset)];
        const prev_y = prev_x - prev_k;

        while (x > prev_x and y > prev_y) {
            try ops.append(allocator, .eq);
            x -= 1;
            y -= 1;
        }
        if (x == prev_x) {
            try ops.append(allocator, .ins);
            y -= 1;
        } else {
            try ops.append(allocator, .del);
            x -= 1;
        }
    }
    while (x > 0 and y > 0) {
        try ops.append(allocator, .eq);
        x -= 1;
        y -= 1;
    }
    std.mem.reverse(Op, ops.items);

    // 4. Coalesce consecutive non-equal ops into clean Hunks
    var oi: usize = prefix;
    var ni: usize = prefix;
    var i: usize = 0;
    while (i < ops.items.len) {
        if (ops.items[i] == .eq) {
            oi += 1;
            ni += 1;
            i += 1;
            continue;
        }
        const hs_old = oi;
        const hs_new = ni;
        var hc_old: usize = 0;
        var hc_new: usize = 0;
        while (i < ops.items.len and ops.items[i] != .eq) : (i += 1) {
            if (ops.items[i] == .del) {
                oi += 1;
                hc_old += 1;
            } else {
                ni += 1;
                hc_new += 1;
            }
        }
        try out_hunks.append(allocator, .{
            .old_start = hs_old,
            .old_count = hc_old,
            .new_start = hs_new,
            .new_count = hc_new,
        });
    }
}

/// Compute per-line gutter marks (staged + unstaged + merge conflicts) and unstaged hunks.
pub fn computeBufferMarks(
    allocator: Allocator,
    head_text: ?[]const u8,
    index_text: ?[]const u8,
    live_text: []const u8,
    line_count: usize,
    conflicts: []const ConflictBlock,
    out_marks: *std.ArrayList(LineMark),
    out_hunks: *std.ArrayList(Hunk),
) !void {
    out_marks.clearRetainingCapacity();
    try out_marks.resize(allocator, line_count);
    @memset(out_marks.items, .none);
    out_hunks.clearRetainingCapacity();

    // 1. Staged marks: diff(HEAD -> index), then map onto live buffer if index == live or close
    if (index_text) |idx_t| {
        if (head_text) |head_t| {
            var staged_hunks: std.ArrayList(Hunk) = .empty;
            defer staged_hunks.deinit(allocator);
            try computeLineDiff(allocator, head_t, idx_t, &staged_hunks);
            applyHunksToMarks(staged_hunks.items, out_marks.items, true);
        } else {
            // Newly `git add`ed file (in index, not yet in HEAD) -> staged_added
            for (out_marks.items) |*m| m.* = .staged_added;
        }

        // 2. Unstaged marks & hunks: diff(index -> live_text)
        try computeLineDiff(allocator, idx_t, live_text, out_hunks);
        applyHunksToMarks(out_hunks.items, out_marks.items, false);
    } else if (head_text) |head_t| {
        try computeLineDiff(allocator, head_t, live_text, out_hunks);
        applyHunksToMarks(out_hunks.items, out_marks.items, false);
    } else if (live_text.len > 0) {
        // Untracked file inside a git repo: mark lines as added
        for (out_marks.items) |*m| m.* = .added;
        try out_hunks.append(allocator, .{
            .old_start = 0,
            .old_count = 0,
            .new_start = 0,
            .new_count = line_count,
        });
    }

    // 3. Overlay merge conflict block marks (highest priority!)
    for (conflicts) |blk| {
        if (blk.start_line < out_marks.items.len) out_marks.items[blk.start_line] = .conflict_marker_ours;
        const ours_end = blk.base_line orelse blk.sep_line;
        var l = blk.start_line + 1;
        while (l < ours_end and l < out_marks.items.len) : (l += 1) {
            out_marks.items[l] = .conflict_ours;
        }
        if (blk.base_line) |bl| {
            var bl_i = bl;
            while (bl_i < blk.sep_line and bl_i < out_marks.items.len) : (bl_i += 1) {
                out_marks.items[bl_i] = .conflict_base;
            }
        }
        if (blk.sep_line < out_marks.items.len) out_marks.items[blk.sep_line] = .conflict_sep;
        var tl = blk.sep_line + 1;
        while (tl < blk.end_line and tl < out_marks.items.len) : (tl += 1) {
            out_marks.items[tl] = .conflict_theirs;
        }
        if (blk.end_line < out_marks.items.len) out_marks.items[blk.end_line] = .conflict_marker_theirs;
    }
}

fn applyHunksToMarks(hunks: []const Hunk, marks: []LineMark, staged: bool) void {
    if (marks.len == 0) return;
    for (hunks) |h| {
        if (h.new_count == 0 and h.old_count > 0) {
            // Pure deletion
            if (h.new_start == 0) {
                marks[0] = if (staged) .staged_deleted else .deleted_top;
            } else {
                const row = @min(h.new_start - 1, marks.len - 1);
                marks[row] = if (staged) .staged_deleted else .deleted_below;
            }
        } else if (h.old_count == 0 and h.new_count > 0) {
            // Pure addition
            const mark: LineMark = if (staged) .staged_added else .added;
            var i: usize = 0;
            while (i < h.new_count and h.new_start + i < marks.len) : (i += 1) {
                marks[h.new_start + i] = mark;
            }
        } else {
            // Modification (both old and new lines)
            const mark: LineMark = if (staged) .staged_modified else .modified;
            var i: usize = 0;
            while (i < h.new_count and h.new_start + i < marks.len) : (i += 1) {
                marks[h.new_start + i] = mark;
            }
        }
    }
}

/// Revert the hunk at `cursor_line` back to the corresponding lines from `base_text` in 1 undo group.
pub fn resetHunkAtLine(allocator: Allocator, buf: *Buffer, base_text: []const u8, hunks: []const Hunk, cursor_line: usize) !bool {
    var target: ?Hunk = null;
    for (hunks) |h| {
        const end_incl = if (h.new_count > 0) h.new_start + h.new_count - 1 else h.new_start;
        if (cursor_line >= h.new_start and cursor_line <= end_incl) {
            target = h;
            break;
        }
        if (h.new_count == 0 and h.new_start > 0 and cursor_line == h.new_start - 1) {
            target = h;
            break;
        }
    }
    const h = target orelse return false;

    // Extract base lines `[h.old_start .. h.old_start + h.old_count)`
    var old_lines: std.ArrayList([]const u8) = .empty;
    defer old_lines.deinit(allocator);
    if (base_text.len > 0) {
        var s: usize = 0;
        for (base_text, 0..) |b, i| {
            if (b == '\n') {
                try old_lines.append(allocator, base_text[s..i]);
                s = i + 1;
            }
        }
        if (s < base_text.len) try old_lines.append(allocator, base_text[s..]);
    }

    var repl: std.ArrayList(u8) = .empty;
    defer repl.deinit(allocator);
    var oi: usize = 0;
    while (oi < h.old_count and h.old_start + oi < old_lines.items.len) : (oi += 1) {
        try repl.appendSlice(allocator, old_lines.items[h.old_start + oi]);
        try repl.append(allocator, '\n');
    }

    const del_start = buf.lineStart(@min(h.new_start, buf.lineCount()));
    var del_end = del_start;
    if (h.new_count > 0) {
        const last_line = @min(h.new_start + h.new_count - 1, buf.lineCount() - 1);
        const le = buf.lineEnd(last_line);
        del_end = if (le < buf.len()) le + 1 else le;
        if (le == buf.len() and repl.items.len > 0 and repl.items[repl.items.len - 1] == '\n') {
            repl.items.len -= 1;
        }
    }

    buf.beginUndoGroup();
    if (del_end > del_start) {
        try buf.delete(del_start, del_end - del_start, del_start);
    }
    if (repl.items.len > 0) {
        try buf.insert(del_start, repl.items, del_start);
    }
    return true;
}

// =============================================================================
// Unit Tests
// =============================================================================

test "Git Myers diff produces exact hunks and staged/unstaged gutter marks" {
    const alloc = std.testing.allocator;
    const head = "line 1\nline 2\nline 3\nline 4\n";
    const index = "line 1\nline 2 staged\nline 3\nline 4\n";
    const live = "line 1\nline 2 staged\nline 3\nline 4\nline 5 added\n";

    var marks: std.ArrayList(LineMark) = .empty;
    defer marks.deinit(alloc);
    var hunks: std.ArrayList(Hunk) = .empty;
    defer hunks.deinit(alloc);

    try computeBufferMarks(alloc, head, index, live, 5, &.{}, &marks, &hunks);
    try std.testing.expectEqual(LineMark.none, marks.items[0]);
    try std.testing.expectEqual(LineMark.staged_modified, marks.items[1]);
    try std.testing.expectEqual(LineMark.none, marks.items[2]);
    try std.testing.expectEqual(LineMark.none, marks.items[3]);
    try std.testing.expectEqual(LineMark.added, marks.items[4]);
    try std.testing.expectEqual(@as(usize, 1), hunks.items.len);
    try std.testing.expectEqual(@as(usize, 4), hunks.items[0].new_start);
}

test "Git merge conflict detection and interactive resolution (2-way + diff3 + undo)" {
    const alloc = std.testing.allocator;
    const sample =
        \\before
        \\<<<<<<< HEAD
        \\ours line
        \\||||||| base
        \\base line
        \\=======
        \\theirs line
        \\>>>>>>> feature
        \\after
        \\
    ;
    var buf = try Buffer.initFromSlice(alloc, sample);
    defer buf.deinit();

    var conflicts: std.ArrayList(ConflictBlock) = .empty;
    defer conflicts.deinit(alloc);
    try findConflicts(alloc, &buf, &conflicts);
    try std.testing.expectEqual(@as(usize, 1), conflicts.items.len);
    try std.testing.expectEqualStrings("HEAD", conflicts.items[0].oursName());
    try std.testing.expectEqualStrings("feature", conflicts.items[0].theirsName());
    try std.testing.expectEqual(@as(?usize, 3), conflicts.items[0].base_line);

    // Resolve with `ours`
    _ = try resolveConflict(alloc, &buf, conflicts.items[0], .ours);
    const s_ours = try buf.toOwnedSlice(alloc);
    defer alloc.free(s_ours);
    try std.testing.expectEqualStrings("before\nours line\nafter\n", s_ours);

    // Single undo restores the full conflict block!
    _ = try buf.undo();
    const s_undone = try buf.toOwnedSlice(alloc);
    defer alloc.free(s_undone);
    try std.testing.expectEqualStrings(sample, s_undone);

    // Resolve with `both`
    _ = try resolveConflict(alloc, &buf, conflicts.items[0], .both);
    const s_both = try buf.toOwnedSlice(alloc);
    defer alloc.free(s_both);
    try std.testing.expectEqualStrings("before\nours line\ntheirs line\nafter\n", s_both);

    // Undo and resolve with `base` (diff3)
    _ = try buf.undo();
    _ = try resolveConflict(alloc, &buf, conflicts.items[0], .base);
    const s_base = try buf.toOwnedSlice(alloc);
    defer alloc.free(s_base);
    try std.testing.expectEqualStrings("before\nbase line\nafter\n", s_base);
}

test "Git porcelain status parsing and real temporary repository operations" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const tmp_dir = "/tmp/cim_git_unit_test";
    std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, tmp_dir);
    defer std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    // Initialize a real git repo in /tmp
    const init_res = try std.process.run(alloc, io, .{
        .argv = &.{ "git", "-C", tmp_dir, "init", "-b", "main" },
    });
    alloc.free(init_res.stdout);
    alloc.free(init_res.stderr);

    for ([_][]const []const u8{
        &.{ "git", "-C", tmp_dir, "config", "user.email", "cim@test.local" },
        &.{ "git", "-C", tmp_dir, "config", "user.name", "Cim Test" },
    }) |cmd| {
        const r = try std.process.run(alloc, io, .{ .argv = cmd });
        alloc.free(r.stdout);
        alloc.free(r.stderr);
    }

    const file_path = tmp_dir ++ "/hello.txt";
    {
        var f = try std.Io.Dir.createFileAbsolute(io, file_path, .{});
        try f.writeStreamingAll(io, "one\ntwo\n");
        f.close(io);
    }

    var repo = try GitRepo.init(alloc, io, tmp_dir);
    defer repo.deinit();
    try std.testing.expect(repo.isRepo());
    try std.testing.expectEqualStrings("main", repo.branch);
    try std.testing.expectEqual(FileGitState.untracked, repo.fileState(file_path));

    // Stage -> STAGED
    try std.testing.expect(repo.stageFile("hello.txt"));
    try std.testing.expectEqual(FileGitState.staged, repo.fileState(file_path));

    // Commit -> COMMITTED
    var msg_buf: [128]u8 = undefined;
    const cres = repo.commit("initial commit", &msg_buf);
    try std.testing.expect(cres.ok);
    try std.testing.expectEqual(FileGitState.committed, repo.fileState(file_path));

    // Modify -> MODIFIED + showFileAtRef returns original HEAD content
    {
        var f = try std.Io.Dir.createFileAbsolute(io, file_path, .{ .truncate = true });
        try f.writeStreamingAll(io, "one\ntwo modified\n");
        f.close(io);
    }
    repo.refreshStatus();
    try std.testing.expectEqual(FileGitState.modified, repo.fileState(file_path));

    const head_txt = repo.showFileAtRef(file_path, "HEAD:") orelse unreachable;
    defer alloc.free(head_txt);
    try std.testing.expectEqualStrings("one\ntwo\n", head_txt);

    // Blame + log + branches
    var blame_buf: [160]u8 = undefined;
    const blame = repo.blameLine(file_path, 1, &blame_buf) orelse unreachable;
    try std.testing.expect(std.mem.indexOf(u8, blame, "initial commit") != null);

    repo.refreshLog();
    try std.testing.expectEqual(@as(usize, 1), repo.commits.items.len);
    repo.refreshBranches();
    try std.testing.expectEqual(@as(usize, 1), repo.branches.items.len);
    try std.testing.expect(repo.branches.items[0].is_current);
}
