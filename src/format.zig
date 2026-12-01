const std = @import("std");
const Allocator = std.mem.Allocator;
const posix = std.posix;
const Buffer = @import("buffer.zig").Buffer;
const terminal = @import("terminal.zig");
const ts = @import("treesitter.zig");
const lsp_mod = @import("lsp.zig");

pub const FormatOutcome = struct {
    changed: bool = false,
    cursor: usize = 0,
    backend: []const u8 = "",
};

/// Replace entire buffer contents inside a single undo group (no-op if unchanged),
/// preserving cursor `(row, col)` as closely as possible.
pub fn replaceBufferContent(
    allocator: Allocator,
    buf: *Buffer,
    new_content: []const u8,
    cursor: usize,
) !FormatOutcome {
    const old = try buf.toOwnedSlice(allocator);
    defer allocator.free(old);
    if (std.mem.eql(u8, old, new_content)) {
        return .{ .changed = false, .cursor = cursor };
    }

    const pt = buf.byteToPoint(cursor);
    buf.beginUndoGroup();
    if (buf.len() > 0) {
        try buf.delete(0, buf.len(), cursor);
    }
    if (new_content.len > 0) {
        try buf.insert(0, new_content, 0);
    }
    return .{
        .changed = true,
        .cursor = buf.pointToByte(pt),
    };
}

/// Auto-organize imports for the active buffer.
/// Priority:
/// 1. Active LSP server (`source.organizeImports` code action, e.g. `gopls`)
/// 2. `goimports` CLI (for Go)
/// 3. Built-in native Go import organizer (auto-adds stdlib imports, removes unused, sorts & groups)
pub fn organizeImports(
    allocator: Allocator,
    io: std.Io,
    lsp: *lsp_mod.LspClient,
    lang: ts.LanguageId,
    abs_path: ?[]const u8,
    buf: *Buffer,
    cursor: usize,
) !FormatOutcome {
    // 1. Prefer live LSP `source.organizeImports` (e.g. gopls)
    if (lsp.isRunning() and lsp.initialized) {
        if (abs_path) |ap| {
            const end_line: u32 = @intCast(buf.lineCount());
            if (try lsp.requestOrganizeImportsSync(ap, end_line, 400)) |edits_val| {
                var edits = edits_val;
                defer lsp_mod.freeTextEdits(allocator, &edits);
                if (edits.items.len > 0) {
                    const new_cur = try lsp_mod.applyTextEdits(allocator, buf, edits.items, cursor);
                    return .{ .changed = true, .cursor = new_cur, .backend = "lsp" };
                }
                return .{ .changed = false, .cursor = cursor, .backend = "lsp" };
            }
        }
    }

    if (lang != .go) {
        return .{ .changed = false, .cursor = cursor };
    }

    const src = try buf.toOwnedSlice(allocator);
    defer allocator.free(src);

    // 2. Try `goimports` CLI if installed on PATH
    if (try pipeCommand(allocator, io, &.{"goimports"}, src)) |organized| {
        defer allocator.free(organized);
        var res = try replaceBufferContent(allocator, buf, organized, cursor);
        res.backend = "goimports";
        return res;
    }

    // 3. Built-in fast native Go import organizer
    if (try organizeGoImportsNative(allocator, src)) |organized| {
        defer allocator.free(organized);
        var res = try replaceBufferContent(allocator, buf, organized, cursor);
        res.backend = "cim-goimports";
        return res;
    }

    return .{ .changed = false, .cursor = cursor };
}

/// Format the active buffer.
/// Priority:
/// 1. Active LSP server (`textDocument/formatting`, e.g. `gopls` / `zls`)
/// 2. Native language formatter via stdin/stdout pipe (`gofmt -s`, `zig fmt --stdin`, `rustfmt`, `clang-format`)
pub fn formatBuffer(
    allocator: Allocator,
    io: std.Io,
    lsp: *lsp_mod.LspClient,
    lang: ts.LanguageId,
    abs_path: ?[]const u8,
    buf: *Buffer,
    cursor: usize,
) !FormatOutcome {
    // 1. Prefer live LSP formatting when available
    if (lsp.isRunning() and lsp.initialized) {
        if (abs_path) |ap| {
            const insert_spaces = (lang != .go);
            if (try lsp.requestFormattingSync(ap, 4, insert_spaces, 400)) |edits_val| {
                var edits = edits_val;
                defer lsp_mod.freeTextEdits(allocator, &edits);
                if (edits.items.len > 0) {
                    const new_cur = try lsp_mod.applyTextEdits(allocator, buf, edits.items, cursor);
                    return .{ .changed = true, .cursor = new_cur, .backend = "lsp" };
                }
                return .{ .changed = false, .cursor = cursor, .backend = "lsp" };
            }
        }
    }

    // 2. External fast formatter CLI
    const argv: []const []const u8 = switch (lang) {
        .go => &.{ "gofmt", "-s" },
        .zig => &.{ "zig", "fmt", "--stdin" },
        .rust => &.{"rustfmt"},
        .c => &.{"clang-format"},
        else => return .{ .changed = false, .cursor = cursor },
    };

    const src = try buf.toOwnedSlice(allocator);
    defer allocator.free(src);

    if (try pipeCommand(allocator, io, argv, src)) |formatted| {
        defer allocator.free(formatted);
        var res = try replaceBufferContent(allocator, buf, formatted, cursor);
        res.backend = argv[0];
        return res;
    }

    return .{ .changed = false, .cursor = cursor };
}

/// Run a child process feeding `input` to stdin and collecting stdout without
/// deadlocking on pipe buffers. Returns `null` if the binary is not found or exits non-zero.
pub fn pipeCommand(
    allocator: Allocator,
    io: std.Io,
    argv: []const []const u8,
    input: []const u8,
) !?[]u8 {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return null;

    var stdin_fd: posix.fd_t = child.stdin.?.handle;
    const stdout_fd: posix.fd_t = child.stdout.?.handle;
    terminal.setNonBlocking(stdin_fd);
    terminal.setNonBlocking(stdout_fd);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var written: usize = 0;
    var stdout_eof = false;
    var read_chunk: [8192]u8 = undefined;

    if (input.len == 0) {
        child.stdin.?.close(io);
        child.stdin = null;
        stdin_fd = -1;
    }

    while (!stdout_eof) {
        var fds: [2]posix.pollfd = undefined;
        var nfds: usize = 0;

        fds[nfds] = .{ .fd = stdout_fd, .events = posix.POLL.IN, .revents = 0 };
        nfds += 1;

        var stdin_slot: ?usize = null;
        if (stdin_fd >= 0) {
            stdin_slot = nfds;
            fds[nfds] = .{ .fd = stdin_fd, .events = posix.POLL.OUT, .revents = 0 };
            nfds += 1;
        }

        _ = posix.poll(fds[0..nfds], 100) catch break;

        if (stdin_slot) |si| {
            if ((fds[si].revents & (posix.POLL.OUT | posix.POLL.ERR | posix.POLL.HUP)) != 0) {
                const rc = std.c.write(stdin_fd, input.ptr + written, input.len - written);
                if (rc > 0) {
                    written += @intCast(rc);
                    if (written >= input.len) {
                        child.stdin.?.close(io);
                        child.stdin = null;
                        stdin_fd = -1;
                    }
                } else {
                    const errno = std.c._errno().*;
                    if (errno != @intFromEnum(posix.E.AGAIN) and errno != @intFromEnum(posix.E.INTR)) {
                        child.stdin.?.close(io);
                        child.stdin = null;
                        stdin_fd = -1;
                    }
                }
            }
        }

        if ((fds[0].revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR)) != 0) {
            while (true) {
                const rc = std.c.read(stdout_fd, &read_chunk, read_chunk.len);
                if (rc > 0) {
                    try out.appendSlice(allocator, read_chunk[0..@intCast(rc)]);
                } else if (rc == 0) {
                    stdout_eof = true;
                    break;
                } else {
                    const errno = std.c._errno().*;
                    if (errno == @intFromEnum(posix.E.AGAIN) or errno == @intFromEnum(posix.E.INTR)) break;
                    stdout_eof = true;
                    break;
                }
            }
        }
    }

    if (child.stdin) |f| {
        f.close(io);
        child.stdin = null;
    }

    const term = child.wait(io) catch {
        out.deinit(allocator);
        return null;
    };
    switch (term) {
        .exited => |code| if (code == 0) return try out.toOwnedSlice(allocator),
        else => {},
    }
    out.deinit(allocator);
    return null;
}

// =============================================================================
// Built-in Fast Go Import Organizer (`organizeGoImportsNative`)
// =============================================================================

const GoImportSpec = struct {
    alias: []const u8, // "", "_", ".", or custom identifier
    path: []const u8, // unquoted import path e.g. "net/http"

    fn localName(self: GoImportSpec) []const u8 {
        if (self.alias.len > 0) return self.alias;
        // Strip major version suffix (/v2, /v3, ...) when deriving default package name
        var p = self.path;
        if (std.mem.lastIndexOfScalar(u8, p, '/')) |slash| {
            const tail = p[slash + 1 ..];
            if (tail.len >= 2 and tail[0] == 'v' and std.ascii.isDigit(tail[1])) {
                p = p[0..slash];
            }
        }
        if (std.mem.lastIndexOfScalar(u8, p, '/')) |slash| {
            return p[slash + 1 ..];
        }
        return p;
    }

    fn isThirdParty(self: GoImportSpec) bool {
        const first_seg = if (std.mem.indexOfScalar(u8, self.path, '/')) |s| self.path[0..s] else self.path;
        return std.mem.indexOfScalar(u8, first_seg, '.') != null;
    }

    fn alwaysKeep(self: GoImportSpec) bool {
        return std.mem.eql(u8, self.alias, "_") or
            std.mem.eql(u8, self.alias, ".") or
            std.mem.eql(u8, self.path, "C");
    }
};

const StdlibMapping = struct {
    pkg: []const u8,
    path: []const u8,
};

const go_stdlib_table = [_]StdlibMapping{
    .{ .pkg = "atomic", .path = "sync/atomic" },
    .{ .pkg = "base32", .path = "encoding/base32" },
    .{ .pkg = "base64", .path = "encoding/base64" },
    .{ .pkg = "big", .path = "math/big" },
    .{ .pkg = "binary", .path = "encoding/binary" },
    .{ .pkg = "bits", .path = "math/bits" },
    .{ .pkg = "bufio", .path = "bufio" },
    .{ .pkg = "bytes", .path = "bytes" },
    .{ .pkg = "cmp", .path = "cmp" },
    .{ .pkg = "context", .path = "context" },
    .{ .pkg = "csv", .path = "encoding/csv" },
    .{ .pkg = "ecdsa", .path = "crypto/ecdsa" },
    .{ .pkg = "ed25519", .path = "crypto/ed25519" },
    .{ .pkg = "embed", .path = "embed" },
    .{ .pkg = "errors", .path = "errors" },
    .{ .pkg = "exec", .path = "os/exec" },
    .{ .pkg = "expvar", .path = "expvar" },
    .{ .pkg = "filepath", .path = "path/filepath" },
    .{ .pkg = "flag", .path = "flag" },
    .{ .pkg = "fmt", .path = "fmt" },
    .{ .pkg = "fs", .path = "io/fs" },
    .{ .pkg = "gob", .path = "encoding/gob" },
    .{ .pkg = "gzip", .path = "compress/gzip" },
    .{ .pkg = "heap", .path = "container/heap" },
    .{ .pkg = "hex", .path = "encoding/hex" },
    .{ .pkg = "hmac", .path = "crypto/hmac" },
    .{ .pkg = "html", .path = "html" },
    .{ .pkg = "http", .path = "net/http" },
    .{ .pkg = "httptest", .path = "net/http/httptest" },
    .{ .pkg = "httputil", .path = "net/http/httputil" },
    .{ .pkg = "io", .path = "io" },
    .{ .pkg = "iter", .path = "iter" },
    .{ .pkg = "json", .path = "encoding/json" },
    .{ .pkg = "list", .path = "container/list" },
    .{ .pkg = "log", .path = "log" },
    .{ .pkg = "maps", .path = "maps" },
    .{ .pkg = "math", .path = "math" },
    .{ .pkg = "md5", .path = "crypto/md5" },
    .{ .pkg = "mime", .path = "mime" },
    .{ .pkg = "multipart", .path = "mime/multipart" },
    .{ .pkg = "net", .path = "net" },
    .{ .pkg = "netip", .path = "net/netip" },
    .{ .pkg = "os", .path = "os" },
    .{ .pkg = "path", .path = "path" },
    .{ .pkg = "pem", .path = "encoding/pem" },
    .{ .pkg = "pprof", .path = "runtime/pprof" },
    .{ .pkg = "rand", .path = "math/rand/v2" },
    .{ .pkg = "reflect", .path = "reflect" },
    .{ .pkg = "regexp", .path = "regexp" },
    .{ .pkg = "ring", .path = "container/ring" },
    .{ .pkg = "rsa", .path = "crypto/rsa" },
    .{ .pkg = "runtime", .path = "runtime" },
    .{ .pkg = "sha1", .path = "crypto/sha1" },
    .{ .pkg = "sha256", .path = "crypto/sha256" },
    .{ .pkg = "sha512", .path = "crypto/sha512" },
    .{ .pkg = "signal", .path = "os/signal" },
    .{ .pkg = "slices", .path = "slices" },
    .{ .pkg = "slog", .path = "log/slog" },
    .{ .pkg = "sort", .path = "sort" },
    .{ .pkg = "sql", .path = "database/sql" },
    .{ .pkg = "strconv", .path = "strconv" },
    .{ .pkg = "strings", .path = "strings" },
    .{ .pkg = "sync", .path = "sync" },
    .{ .pkg = "syscall", .path = "syscall" },
    .{ .pkg = "tar", .path = "archive/tar" },
    .{ .pkg = "template", .path = "text/template" },
    .{ .pkg = "testing", .path = "testing" },
    .{ .pkg = "time", .path = "time" },
    .{ .pkg = "tls", .path = "crypto/tls" },
    .{ .pkg = "unicode", .path = "unicode" },
    .{ .pkg = "unsafe", .path = "unsafe" },
    .{ .pkg = "url", .path = "net/url" },
    .{ .pkg = "utf8", .path = "unicode/utf8" },
    .{ .pkg = "x509", .path = "crypto/x509" },
    .{ .pkg = "xml", .path = "encoding/xml" },
    .{ .pkg = "zip", .path = "archive/zip" },
    .{ .pkg = "zlib", .path = "compress/zlib" },
};

fn lookupStdlib(pkg: []const u8) ?[]const u8 {
    for (go_stdlib_table) |m| {
        if (std.mem.eql(u8, m.pkg, pkg)) return m.path;
    }
    return null;
}

/// Native pure-Zig Go import organizer:
/// - Parses existing `import "..."` and `import (...)` blocks
/// - Removes unused imports (preserving `_`, `.`, and `"C"`)
/// - Auto-adds missing Go standard library imports referenced as `pkg.Symbol`
/// - Sorts and groups imports (stdlib group, blank line, third-party group)
pub fn organizeGoImportsNative(allocator: Allocator, source: []const u8) !?[]u8 {
    // 1. Locate `package <name>` line
    var i: usize = 0;
    var pkg_line_end: ?usize = null;
    while (i < source.len) {
        i = skipWsAndComments(source, i);
        if (i >= source.len) break;
        if (matchKeyword(source, i, "package")) {
            // Advance to end of `package <name>` line
            while (i < source.len and source[i] != '\n') : (i += 1) {}
            if (i < source.len) i += 1;
            pkg_line_end = i;
            break;
        }
        return null; // Not a valid Go source file
    }
    const after_pkg = pkg_line_end orelse return null;

    // 2. Parse all contiguous `import` declarations immediately after `package`
    var existing: std.ArrayList(GoImportSpec) = .empty;
    defer existing.deinit(allocator);

    var body_start = after_pkg;
    var scan = after_pkg;
    while (scan < source.len) {
        const decl_start = skipWsAndComments(source, scan);
        if (decl_start >= source.len or !matchKeyword(source, decl_start, "import")) break;

        var p = skipWsAndComments(source, decl_start + "import".len);
        if (p < source.len and source[p] == '(') {
            p += 1;
            while (p < source.len) {
                p = skipWsAndComments(source, p);
                if (p >= source.len) return null; // unclosed import block
                if (source[p] == ')') {
                    p += 1;
                    break;
                }
                const spec = parseImportSpec(source, &p) orelse return null;
                try existing.append(allocator, spec);
            }
        } else {
            const spec = parseImportSpec(source, &p) orelse return null;
            try existing.append(allocator, spec);
        }
        // Advance past optional semicolon/newline after import declaration
        while (p < source.len and (source[p] == ' ' or source[p] == '\t' or source[p] == ';')) : (p += 1) {}
        if (p < source.len and source[p] == '\n') p += 1;
        scan = p;
        body_start = p;
    }

    // 3. Collect all `pkg.ExportedOrIdent` selector bases referenced in the Go body
    const body = source[body_start..];
    var used_pkgs = std.StringHashMap(void).init(allocator);
    defer used_pkgs.deinit();
    try collectUsedPackages(body, &used_pkgs);

    // 4. Filter existing imports (keep used + `_`/`.`/`"C"`) and deduplicate
    var final_imports: std.ArrayList(GoImportSpec) = .empty;
    defer final_imports.deinit(allocator);

    var have_local = std.StringHashMap(void).init(allocator);
    defer have_local.deinit();
    var have_path = std.StringHashMap(void).init(allocator);
    defer have_path.deinit();

    for (existing.items) |spec| {
        const local = spec.localName();
        if (spec.alwaysKeep() or used_pkgs.contains(local)) {
            if (!have_path.contains(spec.path)) {
                try have_path.put(spec.path, {});
                if (!spec.alwaysKeep()) try have_local.put(local, {});
                try final_imports.append(allocator, spec);
            }
        }
    }

    // 5. Auto-add missing Go stdlib imports referenced in `body`
    var used_it = used_pkgs.keyIterator();
    while (used_it.next()) |pkg_ptr| {
        const pkg = pkg_ptr.*;
        if (have_local.contains(pkg)) continue;
        if (lookupStdlib(pkg)) |std_path| {
            if (!have_path.contains(std_path)) {
                try have_path.put(std_path, {});
                try have_local.put(pkg, {});
                try final_imports.append(allocator, .{ .alias = "", .path = std_path });
            }
        }
    }

    // 6. Split into stdlib vs third-party and sort each group alphabetically
    var std_group: std.ArrayList(GoImportSpec) = .empty;
    defer std_group.deinit(allocator);
    var ext_group: std.ArrayList(GoImportSpec) = .empty;
    defer ext_group.deinit(allocator);

    for (final_imports.items) |sp| {
        if (sp.isThirdParty()) {
            try ext_group.append(allocator, sp);
        } else {
            try std_group.append(allocator, sp);
        }
    }
    const cmpSpec = struct {
        fn lessThan(_: void, a: GoImportSpec, b: GoImportSpec) bool {
            return std.mem.order(u8, a.path, b.path) == .lt;
        }
    }.lessThan;
    std.mem.sort(GoImportSpec, std_group.items, {}, cmpSpec);
    std.mem.sort(GoImportSpec, ext_group.items, {}, cmpSpec);

    // 7. Reassemble source cleanly
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, source[0..after_pkg]);

    const total = std_group.items.len + ext_group.items.len;
    if (total == 1) {
        const sp = if (std_group.items.len == 1) std_group.items[0] else ext_group.items[0];
        try out.appendSlice(allocator, "\nimport ");
        if (sp.alias.len > 0) {
            try out.appendSlice(allocator, sp.alias);
            try out.append(allocator, ' ');
        }
        try out.append(allocator, '"');
        try out.appendSlice(allocator, sp.path);
        try out.appendSlice(allocator, "\"\n");
    } else if (total > 1) {
        try out.appendSlice(allocator, "\nimport (\n");
        for (std_group.items) |sp| {
            try appendImportLine(allocator, &out, sp);
        }
        if (std_group.items.len > 0 and ext_group.items.len > 0) {
            try out.append(allocator, '\n');
        }
        for (ext_group.items) |sp| {
            try appendImportLine(allocator, &out, sp);
        }
        try out.appendSlice(allocator, ")\n");
    }

    const trimmed_body = std.mem.trimStart(u8, body, "\r\n");
    if (trimmed_body.len > 0) {
        try out.append(allocator, '\n');
        try out.appendSlice(allocator, trimmed_body);
    }

    return try out.toOwnedSlice(allocator);
}

fn appendImportLine(allocator: Allocator, out: *std.ArrayList(u8), sp: GoImportSpec) !void {
    try out.append(allocator, '\t');
    if (sp.alias.len > 0) {
        try out.appendSlice(allocator, sp.alias);
        try out.append(allocator, ' ');
    }
    try out.append(allocator, '"');
    try out.appendSlice(allocator, sp.path);
    try out.appendSlice(allocator, "\"\n");
}

fn skipWsAndComments(src: []const u8, start: usize) usize {
    var i = start;
    while (i < src.len) {
        const c = src[i];
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            i += 1;
            continue;
        }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            i += 2;
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            continue;
        }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            i += 2;
            while (i + 1 < src.len and !(src[i] == '*' and src[i + 1] == '/')) : (i += 1) {}
            if (i + 1 < src.len) i += 2;
            continue;
        }
        break;
    }
    return i;
}

fn matchKeyword(src: []const u8, pos: usize, kw: []const u8) bool {
    if (pos + kw.len > src.len) return false;
    if (!std.mem.eql(u8, src[pos .. pos + kw.len], kw)) return false;
    if (pos + kw.len < src.len) {
        const next = src[pos + kw.len];
        if (std.ascii.isAlphanumeric(next) or next == '_') return false;
    }
    return true;
}

fn parseImportSpec(src: []const u8, pos: *usize) ?GoImportSpec {
    var i = skipWsAndComments(src, pos.*);
    if (i >= src.len) return null;

    var alias: []const u8 = "";
    if (src[i] != '"' and src[i] != '`') {
        const a_start = i;
        if (src[i] == '.') {
            i += 1;
        } else {
            while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '_')) : (i += 1) {}
        }
        if (i == a_start) return null;
        alias = src[a_start..i];
        i = skipWsAndComments(src, i);
        if (i >= src.len) return null;
    }

    const quote = src[i];
    if (quote != '"' and quote != '`') return null;
    i += 1;
    const p_start = i;
    while (i < src.len and src[i] != quote and src[i] != '\n') : (i += 1) {}
    if (i >= src.len or src[i] != quote) return null;
    const path = src[p_start..i];
    i += 1;
    // Skip trailing semicolon on the same line
    while (i < src.len and (src[i] == ' ' or src[i] == '\t' or src[i] == ';')) : (i += 1) {}
    pos.* = i;
    return .{ .alias = alias, .path = path };
}

/// Scan Go source body (skipping comments and string/rune/raw literals) to collect
/// package identifier names used in `ident.Selector` expressions.
fn collectUsedPackages(body: []const u8, used: *std.StringHashMap(void)) !void {
    var i: usize = 0;
    while (i < body.len) {
        const c = body[i];
        // Line comment
        if (c == '/' and i + 1 < body.len and body[i + 1] == '/') {
            i += 2;
            while (i < body.len and body[i] != '\n') : (i += 1) {}
            continue;
        }
        // Block comment
        if (c == '/' and i + 1 < body.len and body[i + 1] == '*') {
            i += 2;
            while (i + 1 < body.len and !(body[i] == '*' and body[i + 1] == '/')) : (i += 1) {}
            if (i + 1 < body.len) i += 2;
            continue;
        }
        // Double-quoted or rune literal
        if (c == '"' or c == '\'') {
            const q = c;
            i += 1;
            while (i < body.len) {
                if (body[i] == '\\' and i + 1 < body.len) {
                    i += 2;
                    continue;
                }
                const ch = body[i];
                i += 1;
                if (ch == q or ch == '\n') break;
            }
            continue;
        }
        // Raw string literal
        if (c == '`') {
            i += 1;
            while (i < body.len and body[i] != '`') : (i += 1) {}
            if (i < body.len) i += 1;
            continue;
        }

        // Identifier possibly followed by `.ExportedIdent`
        if (std.ascii.isAlphabetic(c) or c == '_') {
            const prev_is_dot = (i > 0 and body[i - 1] == '.');
            const id_start = i;
            while (i < body.len and (std.ascii.isAlphanumeric(body[i]) or body[i] == '_')) : (i += 1) {}
            const ident = body[id_start..i];
            if (!prev_is_dot and i + 1 < body.len and body[i] == '.') {
                const next_ch = body[i + 1];
                if (std.ascii.isUpper(next_ch)) {
                    try used.put(ident, {});
                }
            }
            continue;
        }
        i += 1;
    }
}

// =============================================================================
// Unit Tests
// =============================================================================

test "organizeGoImportsNative adds stdlib, removes unused, sorts and groups" {
    const alloc = std.testing.allocator;
    const input =
        \\package main
        \\
        \\import (
        \\    "github.com/pkg/errors"
        \\    "os"
        \\    _ "net/http/pprof"
        \\    "strings"
        \\)
        \\
        \\func main() {
        \\    fmt.Println(strings.ToUpper("hi"))
        \\    _ = errors.New("boom")
        \\    _ = http.StatusOK
        \\    _ = filepath.Join("a", "b")
        \\}
    ;

    const organized = (try organizeGoImportsNative(alloc, input)).?;
    defer alloc.free(organized);

    // Unused "os" removed; "fmt", "net/http", "path/filepath" added; grouped & sorted!
    try std.testing.expect(std.mem.indexOf(u8, organized, "\"os\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, organized, "\"fmt\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, organized, "\"net/http\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, organized, "\"path/filepath\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, organized, "_ \"net/http/pprof\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, organized, "\"github.com/pkg/errors\"") != null);

    // Verify stdlib group appears BEFORE third-party group separated by blank line
    const fmt_pos = std.mem.indexOf(u8, organized, "\"fmt\"").?;
    const gh_pos = std.mem.indexOf(u8, organized, "\"github.com/pkg/errors\"").?;
    try std.testing.expect(fmt_pos < gh_pos);
    try std.testing.expect(std.mem.indexOf(u8, organized, "\n\n\t\"github.com/pkg/errors\"") != null);
}

test "formatBuffer runs real gofmt on Go buffers" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.initFromSlice(alloc, "package main\nfunc main(){fmt.Println(1+2)}\n");
    defer buf.deinit();

    var lsp = lsp_mod.LspClient.init(alloc, std.testing.io);
    defer lsp.deinit();

    // First organize imports (adds "fmt"), then format with real `gofmt`!
    _ = try organizeImports(alloc, std.testing.io, &lsp, .go, null, &buf, 0);
    const res = try formatBuffer(alloc, std.testing.io, &lsp, .go, null, &buf, 0);
    try std.testing.expect(res.changed);
    try std.testing.expectEqualStrings("gofmt", res.backend);

    const out = try buf.toOwnedSlice(alloc);
    defer alloc.free(out);
    try std.testing.expectEqualStrings(
        "package main\n\nimport \"fmt\"\n\nfunc main() { fmt.Println(1 + 2) }\n",
        out,
    );
}
