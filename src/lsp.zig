const std = @import("std");
const Allocator = std.mem.Allocator;
const posix = std.posix;
const Buffer = @import("buffer.zig").Buffer;
const terminal = @import("terminal.zig");
const ts = @import("treesitter.zig");

pub const TextEdit = struct {
    start_line: u32,
    start_col: u32,
    end_line: u32,
    end_col: u32,
    new_text: []u8,
};

pub fn freeTextEdits(allocator: Allocator, edits: *std.ArrayList(TextEdit)) void {
    for (edits.items) |e| allocator.free(e.new_text);
    edits.deinit(allocator);
}

/// Apply LSP `TextEdit`s to `buf` in reverse document order inside a single undo group.
/// Returns the updated cursor byte offset.
pub fn applyTextEdits(allocator: Allocator, buf: *Buffer, edits: []const TextEdit, cursor: usize) !usize {
    if (edits.len == 0) return cursor;

    const sorted = try allocator.dupe(TextEdit, edits);
    defer allocator.free(sorted);
    std.mem.sort(TextEdit, sorted, {}, struct {
        fn lessThan(_: void, a: TextEdit, b: TextEdit) bool {
            if (a.start_line != b.start_line) return a.start_line > b.start_line;
            if (a.start_col != b.start_col) return a.start_col > b.start_col;
            if (a.end_line != b.end_line) return a.end_line > b.end_line;
            return a.end_col > b.end_col;
        }
    }.lessThan);

    const cur_pt = buf.byteToPoint(cursor);
    buf.beginUndoGroup();
    for (sorted) |ed| {
        const s_off = buf.pointToByte(.{ .row = ed.start_line, .col = ed.start_col });
        const e_off = buf.pointToByte(.{ .row = ed.end_line, .col = ed.end_col });
        if (e_off > s_off) {
            try buf.delete(s_off, e_off - s_off, cursor);
        }
        if (ed.new_text.len > 0) {
            try buf.insert(s_off, ed.new_text, s_off);
        }
    }
    return buf.pointToByte(cur_pt);
}

pub const DiagSeverity = enum(u8) {
    err = 1,
    warn = 2,
    info = 3,
    hint = 4,
};

pub const Diagnostic = struct {
    uri: []u8,
    start_line: u32,
    start_col: u32,
    end_line: u32,
    end_col: u32,
    severity: DiagSeverity,
    message: []u8,
};

pub const Location = struct {
    file_path: []u8,
    line: u32, // 0-based
    col: u32, // 0-based
};

pub const CompletionItem = struct {
    label: []u8,
    insert_text: []u8,
    detail: []u8,
};

pub const LspEvent = union(enum) {
    initialized,
    diagnostics_updated: []u8, // uri
    definition: Location,
    references: std.ArrayList(Location),
    hover: []u8,
    completion: std.ArrayList(CompletionItem),
    text_edits: std.ArrayList(TextEdit),
};

const PendingReqKind = enum {
    initialize,
    definition,
    references,
    hover,
    completion,
    formatting,
    organize_imports,
};

const PendingReq = struct {
    id: i64,
    kind: PendingReqKind,
};

/// Asynchronous JSON-RPC 2.0 Language Server Protocol client over stdio.
/// Exposes its non-blocking stdout `fd` directly for `poll()` integration in
/// the main editor event loop (zero background threads required, zero mutex contention).
pub const LspClient = struct {
    allocator: Allocator,
    io: std.Io,
    lang: ts.LanguageId = .none,
    child: ?std.process.Child = null,
    stdin_fd: posix.fd_t = -1,
    stdout_fd: posix.fd_t = -1,
    next_id: i64 = 1,
    initialized: bool = false,
    root_uri: []u8 = &.{},

    read_buf: std.ArrayList(u8) = .empty,
    pending_reqs: std.ArrayList(PendingReq) = .empty,
    diagnostics: std.ArrayList(Diagnostic) = .empty,
    events: std.ArrayList(LspEvent) = .empty,

    pub fn init(allocator: Allocator, io: std.Io) LspClient {
        return .{
            .allocator = allocator,
            .io = io,
        };
    }

    pub fn deinit(self: *LspClient) void {
        self.stop();
        self.clearDiagnostics();
        self.diagnostics.deinit(self.allocator);
        self.clearEvents();
        self.events.deinit(self.allocator);
        self.read_buf.deinit(self.allocator);
        self.pending_reqs.deinit(self.allocator);
        if (self.root_uri.len > 0) self.allocator.free(self.root_uri);
    }

    pub fn isRunning(self: *const LspClient) bool {
        return self.child != null and self.stdout_fd >= 0;
    }

    pub fn pollFd(self: *const LspClient) ?posix.fd_t {
        if (self.stdout_fd >= 0) return self.stdout_fd;
        return null;
    }

    pub fn clearDiagnostics(self: *LspClient) void {
        for (self.diagnostics.items) |d| {
            self.allocator.free(d.uri);
            self.allocator.free(d.message);
        }
        self.diagnostics.clearRetainingCapacity();
    }

    pub fn clearEvents(self: *LspClient) void {
        for (self.events.items) |*ev| {
            freeEvent(self.allocator, ev);
        }
        self.events.clearRetainingCapacity();
    }

    pub fn freeEvent(allocator: Allocator, ev: *LspEvent) void {
        switch (ev.*) {
            .initialized => {},
            .diagnostics_updated => |u| allocator.free(u),
            .definition => |loc| allocator.free(loc.file_path),
            .references => |*locs| {
                for (locs.items) |loc| allocator.free(loc.file_path);
                locs.deinit(allocator);
            },
            .hover => |h| allocator.free(h),
            .completion => |*items| {
                for (items.items) |it| {
                    allocator.free(it.label);
                    allocator.free(it.insert_text);
                    allocator.free(it.detail);
                }
                items.deinit(allocator);
            },
            .text_edits => |*edits| freeTextEdits(allocator, edits),
        }
    }

    pub fn serverCommand(lang: ts.LanguageId) ?[]const []const u8 {
        return switch (lang) {
            .zig => &.{"zls"},
            .c => &.{"clangd"},
            .rust => &.{"rust-analyzer"},
            .lua => &.{"lua-language-server"},
            .go => &.{"gopls"},
            .python => &.{ "pyright-langserver", "--stdio" },
            .javascript, .typescript => &.{ "typescript-language-server", "--stdio" },
            else => null,
        };
    }

    pub fn languageIdStr(lang: ts.LanguageId) []const u8 {
        return switch (lang) {
            .zig => "zig",
            .c => "c",
            .rust => "rust",
            .lua => "lua",
            .go => "go",
            .python => "python",
            .javascript => "javascript",
            .typescript => "typescript",
            .markdown => "markdown",
            .mt => "mt",
            .json => "json",
            .toml => "toml",
            .vim => "vim",
            .none => "plaintext",
        };
    }

    pub fn start(self: *LspClient, lang: ts.LanguageId, root_path: []const u8) !bool {
        const argv = serverCommand(lang) orelse return false;
        self.stop();

        const child = std.process.spawn(self.io, .{
            .argv = argv,
            .cwd = .{ .path = root_path },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch return false;

        self.stdin_fd = child.stdin.?.handle;
        self.stdout_fd = child.stdout.?.handle;
        terminal.setNonBlocking(self.stdout_fd);
        self.child = child;
        self.lang = lang;
        self.initialized = false;

        if (self.root_uri.len > 0) self.allocator.free(self.root_uri);
        self.root_uri = try pathToUri(self.allocator, root_path);

        // Send LSP `initialize` request with `rootUri`, `rootPath`, and `workspaceFolders`
        // (required by modern gopls v0.15+ to load packages reliably).
        const req_id = self.allocId();
        try self.pending_reqs.append(self.allocator, .{ .id = req_id, .kind = .initialize });

        const folder_name = std.fs.path.basename(root_path);
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.allocator);
        try appendFmt(self.allocator, &body,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"initialize\",\"params\":{{\"processId\":null,\"rootPath\":",
            .{req_id},
        );
        try appendJsonString(self.allocator, &body, root_path);
        try body.appendSlice(self.allocator, ",\"rootUri\":");
        try appendJsonString(self.allocator, &body, self.root_uri);
        try body.appendSlice(self.allocator, ",\"workspaceFolders\":[{\"uri\":");
        try appendJsonString(self.allocator, &body, self.root_uri);
        try body.appendSlice(self.allocator, ",\"name\":");
        try appendJsonString(self.allocator, &body, if (folder_name.len > 0) folder_name else "workspace");
        try body.appendSlice(self.allocator,
            "}],\"capabilities\":{\"workspace\":{\"applyEdit\":true,\"workspaceFolders\":true,\"configuration\":true,\"workspaceEdit\":{\"documentChanges\":true}},\"textDocument\":{\"synchronization\":{\"didSave\":true,\"dynamicRegistration\":false},\"formatting\":{},\"codeAction\":{\"codeActionLiteralSupport\":{\"codeActionKind\":{\"valueSet\":[\"source.organizeImports\",\"quickfix\",\"refactor\"]}}},\"completion\":{\"completionItem\":{\"snippetSupport\":false}},\"hover\":{\"contentFormat\":[\"plaintext\",\"markdown\"]},\"publishDiagnostics\":{}}}}}",
        );
        self.sendMessage(body.items) catch {
            self.stop();
            return false;
        };
        return true;
    }

    pub fn stop(self: *LspClient) void {
        if (self.child) |*c| {
            if (self.initialized and self.stdin_fd >= 0) {
                self.sendMessage("{\"jsonrpc\":\"2.0\",\"id\":999999,\"method\":\"shutdown\",\"params\":null}") catch {};
                self.sendMessage("{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}") catch {};
            }
            c.kill(self.io);
            self.child = null;
        }
        self.stdin_fd = -1;
        self.stdout_fd = -1;
        self.initialized = false;
        self.lang = .none;
        self.read_buf.clearRetainingCapacity();
        self.pending_reqs.clearRetainingCapacity();
    }

    pub fn didOpen(self: *LspClient, abs_path: []const u8, lang: ts.LanguageId, version: u64, text: []const u8) !void {
        if (!self.isRunning()) return;
        const uri = try pathToUri(self.allocator, abs_path);
        defer self.allocator.free(uri);

        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.allocator);
        try body.appendSlice(self.allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":");
        try appendJsonString(self.allocator, &body, uri);
        try appendFmt(self.allocator, &body, ",\"languageId\":\"{s}\",\"version\":{d},\"text\":", .{ languageIdStr(lang), version });
        try appendJsonString(self.allocator, &body, text);
        try body.appendSlice(self.allocator, "}}}");
        try self.sendMessage(body.items);
    }

    pub fn didChange(self: *LspClient, abs_path: []const u8, version: u64, text: []const u8) !void {
        if (!self.isRunning()) return;
        const uri = try pathToUri(self.allocator, abs_path);
        defer self.allocator.free(uri);

        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.allocator);
        try body.appendSlice(self.allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":");
        try appendJsonString(self.allocator, &body, uri);
        try appendFmt(self.allocator, &body, ",\"version\":{d}}},\"contentChanges\":[{{\"text\":", .{version});
        try appendJsonString(self.allocator, &body, text);
        try body.appendSlice(self.allocator, "}]}}");
        try self.sendMessage(body.items);
    }

    pub fn didSave(self: *LspClient, abs_path: []const u8) !void {
        if (!self.isRunning()) return;
        const uri = try pathToUri(self.allocator, abs_path);
        defer self.allocator.free(uri);

        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.allocator);
        try body.appendSlice(self.allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didSave\",\"params\":{\"textDocument\":{\"uri\":");
        try appendJsonString(self.allocator, &body, uri);
        try body.appendSlice(self.allocator, "}}}");
        try self.sendMessage(body.items);
    }

    pub fn requestDefinition(self: *LspClient, abs_path: []const u8, line: u32, col: u32) !void {
        try self.sendPositionRequest("textDocument/definition", .definition, abs_path, line, col, false);
    }

    pub fn requestReferences(self: *LspClient, abs_path: []const u8, line: u32, col: u32) !void {
        try self.sendPositionRequest("textDocument/references", .references, abs_path, line, col, true);
    }

    pub fn requestHover(self: *LspClient, abs_path: []const u8, line: u32, col: u32) !void {
        try self.sendPositionRequest("textDocument/hover", .hover, abs_path, line, col, false);
    }

    pub fn requestCompletion(self: *LspClient, abs_path: []const u8, line: u32, col: u32) !void {
        try self.sendPositionRequest("textDocument/completion", .completion, abs_path, line, col, false);
    }

    /// Synchronously request `source.organizeImports` code actions (e.g. from `gopls`)
    /// with a bounded poll timeout so format-on-save stays snappy.
    pub fn requestOrganizeImportsSync(
        self: *LspClient,
        abs_path: []const u8,
        end_line: u32,
        timeout_ms: u32,
    ) !?std.ArrayList(TextEdit) {
        if (!self.isRunning() or !self.initialized) return null;
        const uri = try pathToUri(self.allocator, abs_path);
        defer self.allocator.free(uri);

        const req_id = self.allocId();
        try self.pending_reqs.append(self.allocator, .{ .id = req_id, .kind = .organize_imports });

        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.allocator);
        try appendFmt(self.allocator, &body,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"textDocument/codeAction\",\"params\":{{\"textDocument\":{{\"uri\":",
            .{req_id},
        );
        try appendJsonString(self.allocator, &body, uri);
        try appendFmt(self.allocator, &body,
            "}},\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":{d},\"character\":0}}}},\"context\":{{\"diagnostics\":[],\"only\":[\"source.organizeImports\"]}}}}}}",
            .{end_line},
        );
        self.sendMessage(body.items) catch return null;
        return try self.waitForTextEdits(timeout_ms);
    }

    /// Synchronously request `textDocument/formatting` (e.g. from `gopls` or `zls`)
    /// with a bounded poll timeout.
    pub fn requestFormattingSync(
        self: *LspClient,
        abs_path: []const u8,
        tab_size: u32,
        insert_spaces: bool,
        timeout_ms: u32,
    ) !?std.ArrayList(TextEdit) {
        if (!self.isRunning() or !self.initialized) return null;
        const uri = try pathToUri(self.allocator, abs_path);
        defer self.allocator.free(uri);

        const req_id = self.allocId();
        try self.pending_reqs.append(self.allocator, .{ .id = req_id, .kind = .formatting });

        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.allocator);
        try appendFmt(self.allocator, &body,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"textDocument/formatting\",\"params\":{{\"textDocument\":{{\"uri\":",
            .{req_id},
        );
        try appendJsonString(self.allocator, &body, uri);
        try appendFmt(self.allocator, &body,
            "}},\"options\":{{\"tabSize\":{d},\"insertSpaces\":{s}}}}}}}",
            .{ tab_size, if (insert_spaces) "true" else "false" },
        );
        self.sendMessage(body.items) catch return null;
        return try self.waitForTextEdits(timeout_ms);
    }

    fn waitForTextEdits(self: *LspClient, timeout_ms: u32) !?std.ArrayList(TextEdit) {
        var elapsed: u32 = 0;
        while (elapsed < timeout_ms and self.stdout_fd >= 0) {
            var pfd = [_]posix.pollfd{.{
                .fd = self.stdout_fd,
                .events = posix.POLL.IN,
                .revents = 0,
            }};
            const ready = posix.poll(&pfd, 20) catch break;
            if (ready > 0) {
                try self.pump();
                // Check if a `.text_edits` event arrived
                var i: usize = 0;
                while (i < self.events.items.len) : (i += 1) {
                    if (self.events.items[i] == .text_edits) {
                        const ev = self.events.orderedRemove(i);
                        return ev.text_edits;
                    }
                }
            }
            elapsed += 20;
        }
        return null;
    }

    fn sendPositionRequest(
        self: *LspClient,
        method: []const u8,
        kind: PendingReqKind,
        abs_path: []const u8,
        line: u32,
        col: u32,
        with_context: bool,
    ) !void {
        if (!self.isRunning()) return;
        const uri = try pathToUri(self.allocator, abs_path);
        defer self.allocator.free(uri);

        const req_id = self.allocId();
        try self.pending_reqs.append(self.allocator, .{ .id = req_id, .kind = kind });

        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.allocator);
        try appendFmt(self.allocator, &body, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{{\"textDocument\":{{\"uri\":", .{ req_id, method });
        try appendJsonString(self.allocator, &body, uri);
        try appendFmt(self.allocator, &body, "}},\"position\":{{\"line\":{d},\"character\":{d}}}", .{ line, col });
        if (with_context) {
            try body.appendSlice(self.allocator, ",\"context\":{\"includeDeclaration\":true}");
        }
        try body.appendSlice(self.allocator, "}}");
        try self.sendMessage(body.items);
    }

    /// Non-blocking drain of LSP stdout pipe; parses complete Content-Length framed messages.
    pub fn pump(self: *LspClient) !void {
        if (self.stdout_fd < 0) return;

        var chunk: [8192]u8 = undefined;
        while (true) {
            const rc = std.c.read(self.stdout_fd, &chunk, chunk.len);
            if (rc > 0) {
                try self.read_buf.appendSlice(self.allocator, chunk[0..@intCast(rc)]);
            } else if (rc == 0) {
                self.stop();
                return;
            } else {
                const errno = std.c._errno().*;
                if (errno == @intFromEnum(posix.E.AGAIN) or errno == @intFromEnum(posix.E.INTR)) {
                    break;
                }
                self.stop();
                return;
            }
        }

        // Extract complete JSON-RPC frames
        while (true) {
            const data = self.read_buf.items;
            const sep = std.mem.indexOf(u8, data, "\r\n\r\n") orelse break;
            const headers = data[0..sep];
            const content_len = parseContentLength(headers) orelse {
                // Corrupt header; drop up to separator
                self.consumeReadBuf(sep + 4);
                continue;
            };
            const body_start = sep + 4;
            if (data.len < body_start + content_len) break;

            const payload = try self.allocator.dupe(u8, data[body_start .. body_start + content_len]);
            defer self.allocator.free(payload);
            self.consumeReadBuf(body_start + content_len);

            self.handleJsonPayload(payload) catch {};
        }
    }

    fn consumeReadBuf(self: *LspClient, n: usize) void {
        const rem = self.read_buf.items.len - n;
        if (rem > 0) {
            std.mem.copyForwards(u8, self.read_buf.items[0..rem], self.read_buf.items[n..]);
        }
        self.read_buf.items.len = rem;
    }

    fn handleJsonPayload(self: *LspClient, payload: []const u8) !void {
        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{});
        defer parsed.deinit();

        const root = switch (parsed.value) {
            .object => |obj| obj,
            else => return,
        };

        // Notification or Server-to-Client Request (has "method")
        if (root.get("method")) |mval| {
            const method = if (mval == .string) mval.string else "";
            if (root.get("id")) |req_id_val| {
                // Server-to-client request (e.g. `workspace/configuration`, `client/registerCapability`,
                // `window/workDoneProgress/create`) — MUST send a JSON-RPC reply so gopls never stalls!
                try self.replyToServerRequest(req_id_val, method, root.get("params"));
                return;
            }
            if (std.mem.eql(u8, method, "textDocument/publishDiagnostics")) {
                if (root.get("params")) |params| {
                    try self.handlePublishDiagnostics(params);
                }
            }
            return;
        }

        // Response to one of our requests
        if (root.get("id")) |id_val| {
            const resp_id: i64 = switch (id_val) {
                .integer => |i| i,
                else => return,
            };
            const kind = self.takePendingReq(resp_id) orelse return;
            const result = root.get("result") orelse return;

            switch (kind) {
                .initialize => {
                    self.initialized = true;
                    try self.sendMessage("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
                    try self.events.append(self.allocator, .initialized);
                },
                .definition => {
                    if (parseFirstLocation(self.allocator, result)) |loc| {
                        try self.events.append(self.allocator, .{ .definition = loc });
                    }
                },
                .references => {
                    const locs = try parseAllLocations(self.allocator, result);
                    try self.events.append(self.allocator, .{ .references = locs });
                },
                .hover => {
                    if (parseHoverText(self.allocator, result)) |txt| {
                        try self.events.append(self.allocator, .{ .hover = txt });
                    }
                },
                .completion => {
                    const items = try parseCompletions(self.allocator, result);
                    try self.events.append(self.allocator, .{ .completion = items });
                },
                .formatting => {
                    const edits = try parseTextEditsArray(self.allocator, result);
                    try self.events.append(self.allocator, .{ .text_edits = edits });
                },
                .organize_imports => {
                    const edits = try parseCodeActionEdits(self.allocator, result);
                    try self.events.append(self.allocator, .{ .text_edits = edits });
                },
            }
        }
    }

    fn replyToServerRequest(self: *LspClient, id_val: std.json.Value, method: []const u8, params: ?std.json.Value) !void {
        if (self.stdin_fd < 0) return;
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.allocator);

        try body.appendSlice(self.allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
        switch (id_val) {
            .integer => |i| try appendFmt(self.allocator, &body, "{d}", .{i}),
            .string => |s| try appendJsonString(self.allocator, &body, s),
            else => try body.appendSlice(self.allocator, "null"),
        }

        if (std.mem.eql(u8, method, "workspace/configuration")) {
            // Reply with an array of `{}` matching the requested item count
            var count: usize = 1;
            if (params) |pv| {
                if (pv == .object) {
                    if (pv.object.get("items")) |iv| {
                        if (iv == .array) count = iv.array.items.len;
                    }
                }
            }
            try body.appendSlice(self.allocator, ",\"result\":[");
            for (0..count) |i| {
                if (i > 0) try body.append(self.allocator, ',');
                try body.appendSlice(self.allocator, "{}");
            }
            try body.appendSlice(self.allocator, "]}");
        } else {
            try body.appendSlice(self.allocator, ",\"result\":null}");
        }
        self.sendMessage(body.items) catch {};
    }

    fn handlePublishDiagnostics(self: *LspClient, params: std.json.Value) !void {
        const obj = switch (params) {
            .object => |o| o,
            else => return,
        };
        const uri_val = obj.get("uri") orelse return;
        if (uri_val != .string) return;
        const uri = uri_val.string;

        // Remove old diagnostics for this URI
        var i: usize = 0;
        while (i < self.diagnostics.items.len) {
            if (std.mem.eql(u8, self.diagnostics.items[i].uri, uri)) {
                const old = self.diagnostics.swapRemove(i);
                self.allocator.free(old.uri);
                self.allocator.free(old.message);
            } else {
                i += 1;
            }
        }

        const diags_val = obj.get("diagnostics") orelse return;
        if (diags_val != .array) return;

        for (diags_val.array.items) |dval| {
            const dobj = switch (dval) {
                .object => |o| o,
                else => continue,
            };
            const range = switch (dobj.get("range") orelse continue) {
                .object => |o| o,
                else => continue,
            };
            const range_start = switch (range.get("start") orelse continue) {
                .object => |o| o,
                else => continue,
            };
            const range_end = switch (range.get("end") orelse continue) {
                .object => |o| o,
                else => continue,
            };
            const sl = getJsonU32(range_start, "line") orelse 0;
            const sc = getJsonU32(range_start, "character") orelse 0;
            const el = getJsonU32(range_end, "line") orelse sl;
            const ec = getJsonU32(range_end, "character") orelse (sc + 1);
            const sev_raw = getJsonU32(dobj, "severity") orelse 1;
            const sev: DiagSeverity = switch (sev_raw) {
                1 => .err,
                2 => .warn,
                3 => .info,
                else => .hint,
            };
            const msg = if (dobj.get("message")) |mv| (if (mv == .string) mv.string else "") else "";

            try self.diagnostics.append(self.allocator, .{
                .uri = try self.allocator.dupe(u8, uri),
                .start_line = sl,
                .start_col = sc,
                .end_line = el,
                .end_col = ec,
                .severity = sev,
                .message = try self.allocator.dupe(u8, msg),
            });
        }

        try self.events.append(self.allocator, .{ .diagnostics_updated = try self.allocator.dupe(u8, uri) });
    }

    fn takePendingReq(self: *LspClient, id: i64) ?PendingReqKind {
        for (self.pending_reqs.items, 0..) |req, idx| {
            if (req.id == id) {
                _ = self.pending_reqs.swapRemove(idx);
                return req.kind;
            }
        }
        return null;
    }

    fn allocId(self: *LspClient) i64 {
        const id = self.next_id;
        self.next_id += 1;
        return id;
    }

    fn sendMessage(self: *LspClient, json_body: []const u8) !void {
        if (self.stdin_fd < 0) return error.NotRunning;
        var hdr_buf: [64]u8 = undefined;
        const hdr = std.fmt.bufPrint(&hdr_buf, "Content-Length: {d}\r\n\r\n", .{json_body.len}) catch unreachable;
        try terminal.writeAllFd(self.stdin_fd, hdr);
        try terminal.writeAllFd(self.stdin_fd, json_body);
    }
};

// =============================================================================
// JSON & URI Helpers
// =============================================================================

pub fn pathToUri(allocator: Allocator, abs_path: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "file://");
    for (abs_path) |c| {
        const unreserved = std.ascii.isAlphanumeric(c) or c == '/' or c == '-' or c == '_' or c == '.' or c == '~' or c == ':';
        if (unreserved) {
            try out.append(allocator, c);
        } else {
            var buf: [3]u8 = undefined;
            const enc = std.fmt.bufPrint(&buf, "%{X:0>2}", .{c}) catch unreachable;
            try out.appendSlice(allocator, enc);
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn uriToPath(allocator: Allocator, uri: []const u8) ![]u8 {
    const raw = if (std.mem.startsWith(u8, uri, "file://")) uri[7..] else uri;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '%' and i + 2 < raw.len) {
            const hex = std.fmt.parseInt(u8, raw[i + 1 .. i + 3], 16) catch {
                try out.append(allocator, raw[i]);
                i += 1;
                continue;
            };
            try out.append(allocator, hex);
            i += 3;
        } else {
            try out.append(allocator, raw[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

fn parseContentLength(headers: []const u8) ?usize {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    while (lines.next()) |line| {
        if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
            const val = std.mem.trim(u8, line["Content-Length:".len..], " \t");
            return std.fmt.parseInt(usize, val, 10) catch null;
        }
    }
    return null;
}

fn getJsonU32(obj: std.json.ObjectMap, key: []const u8) ?u32 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |i| if (i >= 0) @intCast(i) else 0,
        else => null,
    };
}

fn parseLocationObj(allocator: Allocator, val: std.json.Value) ?Location {
    const obj = switch (val) {
        .object => |o| o,
        else => return null,
    };
    const uri_v = obj.get("uri") orelse obj.get("targetUri") orelse return null;
    if (uri_v != .string) return null;
    const range_v = obj.get("range") orelse obj.get("targetSelectionRange") orelse obj.get("targetRange") orelse return null;
    const range = switch (range_v) {
        .object => |o| o,
        else => return null,
    };
    const start = switch (range.get("start") orelse return null) {
        .object => |o| o,
        else => return null,
    };
    const path = uriToPath(allocator, uri_v.string) catch return null;
    return .{
        .file_path = path,
        .line = getJsonU32(start, "line") orelse 0,
        .col = getJsonU32(start, "character") orelse 0,
    };
}

fn parseFirstLocation(allocator: Allocator, result: std.json.Value) ?Location {
    return switch (result) {
        .object => parseLocationObj(allocator, result),
        .array => |arr| if (arr.items.len > 0) parseLocationObj(allocator, arr.items[0]) else null,
        else => null,
    };
}

fn parseAllLocations(allocator: Allocator, result: std.json.Value) !std.ArrayList(Location) {
    var locs: std.ArrayList(Location) = .empty;
    switch (result) {
        .array => |arr| {
            for (arr.items) |it| {
                if (parseLocationObj(allocator, it)) |loc| {
                    try locs.append(allocator, loc);
                }
            }
        },
        .object => {
            if (parseLocationObj(allocator, result)) |loc| {
                try locs.append(allocator, loc);
            }
        },
        else => {},
    }
    return locs;
}

fn parseHoverText(allocator: Allocator, result: std.json.Value) ?[]u8 {
    const obj = switch (result) {
        .object => |o| o,
        else => return null,
    };
    const contents = obj.get("contents") orelse return null;
    switch (contents) {
        .string => |s| return allocator.dupe(u8, s) catch null,
        .object => |co| {
            if (co.get("value")) |vv| {
                if (vv == .string) return allocator.dupe(u8, vv.string) catch null;
            }
        },
        .array => |arr| {
            var out: std.ArrayList(u8) = .empty;
            for (arr.items) |it| {
                if (it == .string) {
                    out.appendSlice(allocator, it.string) catch {};
                    out.append(allocator, '\n') catch {};
                } else if (it == .object) {
                    if (it.object.get("value")) |vv| {
                        if (vv == .string) {
                            out.appendSlice(allocator, vv.string) catch {};
                            out.append(allocator, '\n') catch {};
                        }
                    }
                }
            }
            if (out.items.len > 0) return out.toOwnedSlice(allocator) catch null;
            out.deinit(allocator);
        },
        else => {},
    }
    return null;
}

fn parseCompletions(allocator: Allocator, result: std.json.Value) !std.ArrayList(CompletionItem) {
    var out: std.ArrayList(CompletionItem) = .empty;
    const arr_items: []const std.json.Value = switch (result) {
        .array => |a| a.items,
        .object => |o| if (o.get("items")) |iv| (if (iv == .array) iv.array.items else &.{}) else &.{},
        else => &.{},
    };
    const cap = @min(arr_items.len, 64);
    for (arr_items[0..cap]) |it| {
        const obj = switch (it) {
            .object => |o| o,
            else => continue,
        };
        const label = if (obj.get("label")) |lv| (if (lv == .string) lv.string else continue) else continue;
        const ins = if (obj.get("insertText")) |iv| (if (iv == .string) iv.string else label) else label;
        const det = if (obj.get("detail")) |dv| (if (dv == .string) dv.string else "") else "";
        try out.append(allocator, .{
            .label = try allocator.dupe(u8, label),
            .insert_text = try allocator.dupe(u8, ins),
            .detail = try allocator.dupe(u8, det),
        });
    }
    return out;
}

fn parseOneTextEdit(allocator: Allocator, val: std.json.Value) ?TextEdit {
    const obj = switch (val) {
        .object => |o| o,
        else => return null,
    };
    const range = switch (obj.get("range") orelse return null) {
        .object => |o| o,
        else => return null,
    };
    const rstart = switch (range.get("start") orelse return null) {
        .object => |o| o,
        else => return null,
    };
    const rend = switch (range.get("end") orelse return null) {
        .object => |o| o,
        else => return null,
    };
    const new_text_v = obj.get("newText") orelse return null;
    if (new_text_v != .string) return null;

    return .{
        .start_line = getJsonU32(rstart, "line") orelse 0,
        .start_col = getJsonU32(rstart, "character") orelse 0,
        .end_line = getJsonU32(rend, "line") orelse 0,
        .end_col = getJsonU32(rend, "character") orelse 0,
        .new_text = allocator.dupe(u8, new_text_v.string) catch return null,
    };
}

fn parseTextEditsArray(allocator: Allocator, val: std.json.Value) !std.ArrayList(TextEdit) {
    var out: std.ArrayList(TextEdit) = .empty;
    if (val != .array) return out;
    for (val.array.items) |item| {
        if (parseOneTextEdit(allocator, item)) |ed| {
            try out.append(allocator, ed);
        }
    }
    return out;
}

/// Extract `TextEdit`s from LSP `textDocument/codeAction` responses
/// (handles both `edit.changes[uri]` and `edit.documentChanges[*].edits`, as used by `gopls`).
fn parseCodeActionEdits(allocator: Allocator, val: std.json.Value) !std.ArrayList(TextEdit) {
    var out: std.ArrayList(TextEdit) = .empty;
    if (val != .array) return out;

    for (val.array.items) |action_v| {
        const action = switch (action_v) {
            .object => |o| o,
            else => continue,
        };
        const edit = switch (action.get("edit") orelse continue) {
            .object => |o| o,
            else => continue,
        };

        // 1. `edit.documentChanges` (preferred by gopls)
        if (edit.get("documentChanges")) |dc_v| {
            if (dc_v == .array) {
                for (dc_v.array.items) |entry_v| {
                    const entry = switch (entry_v) {
                        .object => |o| o,
                        else => continue,
                    };
                    if (entry.get("edits")) |edits_v| {
                        if (edits_v == .array) {
                            for (edits_v.array.items) |ev| {
                                if (parseOneTextEdit(allocator, ev)) |te| {
                                    try out.append(allocator, te);
                                }
                            }
                        }
                    }
                }
            }
        }

        // 2. `edit.changes` map (`uri -> TextEdit[]`)
        if (edit.get("changes")) |ch_v| {
            if (ch_v == .object) {
                var it = ch_v.object.iterator();
                while (it.next()) |kv| {
                    if (kv.value_ptr.* == .array) {
                        for (kv.value_ptr.array.items) |ev| {
                            if (parseOneTextEdit(allocator, ev)) |te| {
                                try out.append(allocator, te);
                            }
                        }
                    }
                }
            }
        }
    }
    return out;
}

/// Locate the nearest project root walking upward from `file_abs_path` using
/// language-specific markers so e.g. `gopls` anchors to `go.work`/`go.mod`
/// (or the file's own directory if standalone) rather than an unrelated parent `.git` or `build.zig`.
pub fn findProjectRoot(allocator: Allocator, io: std.Io, lang: ts.LanguageId, file_abs_path: []const u8, fallback: []const u8) ![]u8 {
    const file_dir = std.fs.path.dirname(file_abs_path) orelse return allocator.dupe(u8, fallback);

    if (lang == .go) {
        // Priority 1: `go.work` workspace root
        if (try walkUpForMarker(allocator, io, file_dir, "go.work")) |r| return r;
        // Priority 2: `go.mod` module root
        if (try walkUpForMarker(allocator, io, file_dir, "go.mod")) |r| return r;
        // Standalone Go file with no go.mod: use the file's own directory so gopls ad-hoc view finds it!
        return allocator.dupe(u8, file_dir);
    }

    const lang_markers: []const []const u8 = switch (lang) {
        .zig => &.{ "build.zig", "build.zig.zon" },
        .rust => &.{"Cargo.toml"},
        .c => &.{ "compile_commands.json", "CMakeLists.txt", "Makefile" },
        .python => &.{ "pyproject.toml", "pyrightconfig.json", "setup.py" },
        .javascript, .typescript => &.{ "tsconfig.json", "package.json" },
        else => &.{},
    };
    for (lang_markers) |m| {
        if (try walkUpForMarker(allocator, io, file_dir, m)) |r| return r;
    }
    if (try walkUpForMarker(allocator, io, file_dir, ".git")) |r| return r;
    return allocator.dupe(u8, fallback);
}

fn walkUpForMarker(allocator: Allocator, io: std.Io, start_dir: []const u8, marker: []const u8) !?[]u8 {
    var dir = start_dir;
    var depth: usize = 0;
    while (depth < 16) : (depth += 1) {
        const candidate = try std.fs.path.join(allocator, &.{ dir, marker });
        defer allocator.free(candidate);
        if (std.Io.Dir.accessAbsolute(io, candidate, .{})) |_| {
            return try allocator.dupe(u8, dir);
        } else |_| {}
        const parent = std.fs.path.dirname(dir) orelse break;
        if (std.mem.eql(u8, parent, dir)) break;
        dir = parent;
    }
    return null;
}

fn appendFmt(allocator: Allocator, list: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) !void {
    var tmp: [512]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, fmt, args) catch {
        const owned = try std.fmt.allocPrint(allocator, fmt, args);
        defer allocator.free(owned);
        try list.appendSlice(allocator, owned);
        return;
    };
    try list.appendSlice(allocator, s);
}

fn appendJsonString(allocator: Allocator, list: *std.ArrayList(u8), s: []const u8) !void {
    try list.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try list.appendSlice(allocator, "\\\""),
            '\\' => try list.appendSlice(allocator, "\\\\"),
            '\n' => try list.appendSlice(allocator, "\\n"),
            '\r' => try list.appendSlice(allocator, "\\r"),
            '\t' => try list.appendSlice(allocator, "\\t"),
            else => if (c < 0x20) {
                var ubuf: [6]u8 = undefined;
                const esc = std.fmt.bufPrint(&ubuf, "\\u{x:0>4}", .{c}) catch unreachable;
                try list.appendSlice(allocator, esc);
            } else {
                try list.append(allocator, c);
            },
        }
    }
    try list.append(allocator, '"');
}

// =============================================================================
// Unit Tests
// =============================================================================

test "LSP Content-Length framing and diagnostics parser" {
    const alloc = std.testing.allocator;
    var client = LspClient.init(alloc, std.testing.io);
    defer client.deinit();

    const json =
        \\{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///tmp/test.zig","diagnostics":[{"range":{"start":{"line":4,"character":2},"end":{"line":4,"character":10}},"severity":1,"message":"undeclared identifier 'foo'"}]}}
    ;
    try client.handleJsonPayload(json);

    try std.testing.expectEqual(@as(usize, 1), client.diagnostics.items.len);
    try std.testing.expectEqual(@as(u32, 4), client.diagnostics.items[0].start_line);
    try std.testing.expectEqual(DiagSeverity.err, client.diagnostics.items[0].severity);
    try std.testing.expectEqualStrings("undeclared identifier 'foo'", client.diagnostics.items[0].message);
}

test "LSP CodeAction organizeImports parser and applyTextEdits" {
    const alloc = std.testing.allocator;
    const json =
        \\[{"title":"Organize Imports","kind":"source.organizeImports","edit":{"documentChanges":[{"textDocument":{"uri":"file:///tmp/main.go","version":1},"edits":[{"range":{"start":{"line":2,"character":0},"end":{"line":3,"character":0}},"newText":"import \"fmt\"\n"}]}]}}]
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();

    var edits = try parseCodeActionEdits(alloc, parsed.value);
    defer freeTextEdits(alloc, &edits);
    try std.testing.expectEqual(@as(usize, 1), edits.items.len);

    var buf = try Buffer.initFromSlice(alloc, "package main\n\nimport \"os\"\nfunc main() { fmt.Println() }\n");
    defer buf.deinit();
    _ = try applyTextEdits(alloc, &buf, edits.items, 0);

    const result = try buf.toOwnedSlice(alloc);
    defer alloc.free(result);
    try std.testing.expectEqualStrings("package main\n\nimport \"fmt\"\nfunc main() { fmt.Println() }\n", result);
}

test "LSP pathToUri percent-encodes and findProjectRoot isolates Go modules" {
    const alloc = std.testing.allocator;
    const uri = try pathToUri(alloc, "/tmp/my app/main.go");
    defer alloc.free(uri);
    try std.testing.expectEqualStrings("file:///tmp/my%20app/main.go", uri);

    // For a Go file inside this Zig repo (which has build.zig, no go.mod),
    // findProjectRoot must return the file's own directory rather than the Zig repo root.
    const root = try findProjectRoot(alloc, std.testing.io, .go, "/home/nate/cim/src/demo.go", "/home/nate/cim");
    defer alloc.free(root);
    try std.testing.expectEqualStrings("/home/nate/cim/src", root);
}
