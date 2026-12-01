const std = @import("std");
const posix = std.posix;
const Allocator = std.mem.Allocator;

pub const CursorShape = enum(u8) {
    block = 2, // steady block (Normal/Visual)
    underline = 4, // steady underline (Replace/Operator)
    bar = 6, // steady bar (Insert/Minibuffer)
};

pub const Modifiers = packed struct(u8) {
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    super: bool = false,
    _pad: u4 = 0,

    pub const none: Modifiers = .{};

    pub fn fromKittyBits(bits: u32) Modifiers {
        // Kitty protocol encodes modifiers as (1 + bitmask):
        // shift=1, alt=2, ctrl=4, super=8
        const mask = if (bits > 0) bits - 1 else 0;
        return .{
            .shift = (mask & 1) != 0,
            .alt = (mask & 2) != 0,
            .ctrl = (mask & 4) != 0,
            .super = (mask & 8) != 0,
        };
    }

    pub fn eql(a: Modifiers, b: Modifiers) bool {
        return @as(u8, @bitCast(a)) == @as(u8, @bitCast(b));
    }
};

pub const KeyCode = union(enum) {
    char: u21,
    enter,
    tab,
    backspace,
    escape,
    up,
    down,
    left,
    right,
    home,
    end,
    page_up,
    page_down,
    insert,
    delete,
    f: u8,
};

pub const KeyEvent = struct {
    code: KeyCode,
    mods: Modifiers = .none,

    pub fn isChar(self: KeyEvent, c: u21) bool {
        return switch (self.code) {
            .char => |ch| ch == c and !self.mods.ctrl and !self.mods.alt and !self.mods.super,
            else => false,
        };
    }

    pub fn isCtrl(self: KeyEvent, c: u21) bool {
        return switch (self.code) {
            .char => |ch| std.ascii.toLower(@intCast(@min(ch, 127))) == c and self.mods.ctrl and !self.mods.alt,
            else => false,
        };
    }

    pub fn isAlt(self: KeyEvent, c: u21) bool {
        return switch (self.code) {
            .char => |ch| std.ascii.toLower(@intCast(@min(ch, 127))) == c and self.mods.alt and !self.mods.ctrl,
            else => false,
        };
    }
};

pub const MouseKind = enum {
    press,
    release,
    drag,
    scroll_up,
    scroll_down,
};

pub const MouseEvent = struct {
    kind: MouseKind,
    button: u8,
    row: u16,
    col: u16,
    mods: Modifiers = .none,
};

pub const InputEvent = union(enum) {
    key: KeyEvent,
    mouse: MouseEvent,
    paste: []const u8,
    focus_in,
    focus_out,
    resize,
};

pub const WinSize = struct {
    rows: u16,
    cols: u16,
    xpixel: u16 = 0,
    ypixel: u16 = 0,
};

// Self-pipe for async-signal-safe SIGWINCH notification into poll()
var winch_pipe_wr: posix.fd_t = -1;

fn sigwinchHandler(_: std.posix.SIG) callconv(.c) void {
    if (winch_pipe_wr >= 0) {
        const b: [1]u8 = .{'W'};
        _ = std.c.write(winch_pipe_wr, &b, 1);
    }
}

pub fn writeAllFd(fd: posix.fd_t, bytes: []const u8) !void {
    var written: usize = 0;
    while (written < bytes.len) {
        const rc = std.c.write(fd, bytes.ptr + written, bytes.len - written);
        if (rc < 0) {
            const errno = std.c._errno().*;
            if (errno == @intFromEnum(posix.E.INTR) or errno == @intFromEnum(posix.E.AGAIN)) continue;
            return error.WriteFailed;
        }
        written += @intCast(rc);
    }
}

pub const Terminal = struct {
    tty_fd: posix.fd_t,
    orig_termios: posix.termios,
    winch_rd: posix.fd_t,
    winch_wr: posix.fd_t,
    size: WinSize,
    xtversion: [128]u8 = undefined,
    xtversion_len: usize = 0,
    active: bool = false,

    pub const InitError = error{
        NotATty,
        UnsupportedTerminal,
        TermiosFailed,
        PipeFailed,
        WriteFailed,
    };

    /// Initialize raw mode and verify that the host terminal is built with libghostty.
    ///
    /// Detection checks:
    /// 1. Known libghostty env signatures (`TERM=xterm-ghostty`, `TERM_PROGRAM=ghostty`,
    ///    `GHOSTTY_RESOURCES_DIR`, `LIBGHOSTTY`).
    /// 2. Live `XTVERSION` (`CSI > 0 q`) probe verifying a `ghostty` / `libghostty` reply.
    pub fn init(environ_map: *const std.process.Environ.Map, force_libghostty: bool) InitError!Terminal {
        const fd: posix.fd_t = posix.STDIN_FILENO;
        if (std.c.isatty(fd) == 0 or std.c.isatty(posix.STDOUT_FILENO) == 0) {
            return error.NotATty;
        }

        const orig = posix.tcgetattr(fd) catch return error.TermiosFailed;

        // Enter raw mode first so we can probe XTVERSION cleanly if needed
        var raw = orig;
        raw.iflag.BRKINT = false;
        raw.iflag.ICRNL = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.IXON = false;
        raw.oflag.OPOST = false;
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.IEXTEN = false;
        raw.lflag.ISIG = false;
        raw.cc[@intFromEnum(posix.V.MIN)] = 0;
        raw.cc[@intFromEnum(posix.V.TIME)] = 0;

        posix.tcsetattr(fd, .FLUSH, raw) catch return error.TermiosFailed;
        errdefer posix.tcsetattr(fd, .FLUSH, orig) catch {};

        var term = Terminal{
            .tty_fd = fd,
            .orig_termios = orig,
            .winch_rd = -1,
            .winch_wr = -1,
            .size = queryWinSize(posix.STDOUT_FILENO),
            .active = false,
        };

        // Fast-path environment check for Ghostty / libghostty terminals
        const env_is_ghostty = detectGhosttyEnv(environ_map);

        // Live XTVERSION probe (`CSI > 0 q` + `CSI c` DA1 sentinel)
        const probe_ok = term.probeXtversion();

        if (!force_libghostty and !env_is_ghostty and !probe_ok) {
            return error.UnsupportedTerminal;
        }

        // Create non-blocking self-pipe for SIGWINCH
        var pipe_fds: [2]posix.fd_t = undefined;
        if (std.c.pipe(&pipe_fds) != 0) return error.PipeFailed;
        setNonBlocking(pipe_fds[0]);
        setNonBlocking(pipe_fds[1]);
        term.winch_rd = pipe_fds[0];
        term.winch_wr = pipe_fds[1];
        winch_pipe_wr = pipe_fds[1];

        const sa = posix.Sigaction{
            .handler = .{ .handler = sigwinchHandler },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        posix.sigaction(posix.SIG.WINCH, &sa, null);

        // Enable full libghostty modern protocol suite:
        // - Alternate screen buffer (?1049h)
        // - Kitty Keyboard Protocol push: flags=5 (1=disambiguate + 4=report alternate keys)
        // - Grapheme Cluster Mode (?2027h)
        // - Bracketed Paste (?2004h)
        // - SGR Mouse (?1000h button, ?1002h drag, ?1006h SGR coords)
        // - Focus Reporting (?1004h)
        // - Clear screen
        const enter_seq =
            "\x1b[?1049h" ++
            "\x1b[>5u" ++
            "\x1b[?2027h" ++
            "\x1b[?2004h" ++
            "\x1b[?1000h\x1b[?1002h\x1b[?1006h" ++
            "\x1b[?1004h" ++
            "\x1b[2J\x1b[H";
        try writeAllFd(posix.STDOUT_FILENO, enter_seq);
        term.active = true;

        return term;
    }

    pub fn deinit(self: *Terminal) void {
        if (self.active) {
            const leave_seq =
                "\x1b_Ga=d,d=a,q=2\x1b\\" ++
                "\x1b[?2026l" ++
                "\x1b[?1004l" ++
                "\x1b[?1006l\x1b[?1002l\x1b[?1000l" ++
                "\x1b[?2004l" ++
                "\x1b[?2027l" ++
                "\x1b[<u" ++
                "\x1b[2 q" ++
                "\x1b[?25h" ++
                "\x1b[?1049l";
            writeAllFd(posix.STDOUT_FILENO, leave_seq) catch {};
            self.active = false;
        }
        posix.tcsetattr(self.tty_fd, .FLUSH, self.orig_termios) catch {};
        winch_pipe_wr = -1;
        if (self.winch_rd >= 0) _ = std.c.close(self.winch_rd);
        if (self.winch_wr >= 0) _ = std.c.close(self.winch_wr);
    }

    pub fn refreshSize(self: *Terminal) WinSize {
        // Drain self-pipe
        if (self.winch_rd >= 0) {
            var drain: [64]u8 = undefined;
            while (true) {
                const n = std.c.read(self.winch_rd, &drain, drain.len);
                if (n <= 0) break;
            }
        }
        self.size = queryWinSize(posix.STDOUT_FILENO);
        return self.size;
    }

    /// Write text to the system clipboard via libghostty OSC 52.
    pub fn copyOsc52(allocator: Allocator, text: []const u8) !void {
        const encoder = std.base64.standard.Encoder;
        const encoded_len = encoder.calcSize(text.len);
        const buf = try allocator.alloc(u8, 7 + encoded_len + 2);
        defer allocator.free(buf);
        @memcpy(buf[0..7], "\x1b]52;c;");
        _ = encoder.encode(buf[7 .. 7 + encoded_len], text);
        @memcpy(buf[7 + encoded_len ..], "\x1b\\");
        try writeAllFd(posix.STDOUT_FILENO, buf);
    }

    /// Update terminal window title via OSC 0.
    pub fn setTitle(title: []const u8) void {
        var buf: [256]u8 = undefined;
        const n = @min(title.len, buf.len - 8);
        @memcpy(buf[0..4], "\x1b]0;");
        @memcpy(buf[4 .. 4 + n], title[0..n]);
        buf[4 + n] = 0x07;
        writeAllFd(posix.STDOUT_FILENO, buf[0 .. 5 + n]) catch {};
    }

    pub fn xtversionSlice(self: *const Terminal) []const u8 {
        return self.xtversion[0..self.xtversion_len];
    }

    fn probeXtversion(self: *Terminal) bool {
        // Send XTVERSION (`CSI > 0 q`) followed by DA1 (`CSI c`) as a completion fence
        writeAllFd(posix.STDOUT_FILENO, "\x1b[>0q\x1b[c") catch return false;

        var buf: [512]u8 = undefined;
        var len: usize = 0;

        var pfd = [_]posix.pollfd{.{
            .fd = self.tty_fd,
            .events = posix.POLL.IN,
            .revents = 0,
        }};

        // Wait up to 120ms total (multiple short reads until DA1 'c' arrives)
        var attempts: usize = 0;
        while (attempts < 12 and len < buf.len) : (attempts += 1) {
            const ready = posix.poll(&pfd, 10) catch break;
            if (ready == 0) {
                if (len > 0) break;
                continue;
            }
            const n = std.c.read(self.tty_fd, buf[len..].ptr, buf.len - len);
            if (n <= 0) break;
            len += @intCast(n);
            // Stop once DA1 reply (`\x1b[?...c`) is received
            if (std.mem.indexOfScalar(u8, buf[0..len], 'c') != null) break;
        }

        const reply = buf[0..len];
        // Parse `DCS > | <version> ST` (`\x1bP>| ... \x1b\\`)
        if (std.mem.indexOf(u8, reply, "\x1bP>|")) |start_idx| {
            const content_start = start_idx + 4;
            const end_idx = std.mem.indexOfPos(u8, reply, content_start, "\x1b\\") orelse reply.len;
            const ver = reply[content_start..end_idx];
            const copy_len = @min(ver.len, self.xtversion.len);
            @memcpy(self.xtversion[0..copy_len], ver[0..copy_len]);
            self.xtversion_len = copy_len;
            return containsIgnoreCase(ver, "ghostty");
        }
        return false;
    }
};

pub fn detectGhosttyEnv(environ_map: *const std.process.Environ.Map) bool {
    if (environ_map.get("TERM")) |t| {
        if (containsIgnoreCase(t, "ghostty")) return true;
    }
    if (environ_map.get("TERM_PROGRAM")) |tp| {
        if (containsIgnoreCase(tp, "ghostty")) return true;
    }
    if (environ_map.get("GHOSTTY_RESOURCES_DIR") != null) return true;
    if (environ_map.get("GHOSTTY_BIN_DIR") != null) return true;
    if (environ_map.get("LIBGHOSTTY") != null) return true;
    return false;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var match = true;
        for (0..needle.len) |j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(needle[j])) {
                match = false;
                break;
            }
        }
        if (match) return true;
    }
    return false;
}

fn queryWinSize(fd: posix.fd_t) WinSize {
    var ws: posix.winsize = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
    const TIOCGWINSZ: u32 = 0x5413;
    if (std.c.ioctl(fd, TIOCGWINSZ, @intFromPtr(&ws)) == 0 and ws.row > 0 and ws.col > 0) {
        return .{ .rows = ws.row, .cols = ws.col, .xpixel = ws.xpixel, .ypixel = ws.ypixel };
    }
    return .{ .rows = 24, .cols = 80 };
}

pub fn setNonBlocking(fd: posix.fd_t) void {
    const F_GETFL: c_int = 3;
    const F_SETFL: c_int = 4;
    const O_NONBLOCK: c_int = 0o4000;
    const flags = std.c.fcntl(fd, F_GETFL);
    if (flags >= 0) {
        _ = std.c.fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    }
}

// =============================================================================
// Kitty Keyboard Protocol + SGR Mouse + Bracketed Paste Input Parser
// =============================================================================

pub const InputParser = struct {
    allocator: Allocator,
    buf: std.ArrayList(u8),
    in_paste: bool = false,
    paste_buf: std.ArrayList(u8),

    pub fn init(allocator: Allocator) InputParser {
        return .{
            .allocator = allocator,
            .buf = .empty,
            .in_paste = false,
            .paste_buf = .empty,
        };
    }

    pub fn deinit(self: *InputParser) void {
        self.buf.deinit(self.allocator);
        self.paste_buf.deinit(self.allocator);
    }

    pub fn feed(self: *InputParser, bytes: []const u8) !void {
        try self.buf.appendSlice(self.allocator, bytes);
    }

    /// Parse next available `InputEvent`, consuming its bytes from `self.buf`.
    /// Returns `null` if more bytes are needed or buffer is empty.
    pub fn next(self: *InputParser) Allocator.Error!?InputEvent {
        while (self.buf.items.len > 0) {
            if (self.in_paste) {
                const end_marker = "\x1b[201~";
                if (std.mem.indexOf(u8, self.buf.items, end_marker)) |idx| {
                    try self.paste_buf.appendSlice(self.allocator, self.buf.items[0..idx]);
                    self.consume(idx + end_marker.len);
                    self.in_paste = false;
                    return .{ .paste = self.paste_buf.items };
                } else {
                    // Keep last 5 bytes in case end_marker is split across reads
                    if (self.buf.items.len > 5) {
                        const safe = self.buf.items.len - 5;
                        try self.paste_buf.appendSlice(self.allocator, self.buf.items[0..safe]);
                        self.consume(safe);
                    }
                    return null;
                }
            }

            const b0 = self.buf.items[0];
            if (b0 == 0x1b) {
                return self.parseEscape();
            }

            // Control characters (legacy / non-Kitty fallback)
            if (b0 < 0x20) {
                self.consume(1);
                return .{ .key = decodeControlByte(b0) };
            }
            if (b0 == 0x7f) {
                self.consume(1);
                return .{ .key = .{ .code = .backspace } };
            }

            // UTF-8 character
            const seq_len = std.unicode.utf8ByteSequenceLength(b0) catch {
                self.consume(1);
                continue;
            };
            if (self.buf.items.len < seq_len) return null;
            const cp = std.unicode.utf8Decode(self.buf.items[0..seq_len]) catch {
                self.consume(1);
                continue;
            };
            self.consume(seq_len);
            return .{ .key = .{ .code = .{ .char = cp } } };
        }
        return null;
    }

    fn consume(self: *InputParser, n: usize) void {
        const rem = self.buf.items.len - n;
        if (rem > 0) {
            std.mem.copyForwards(u8, self.buf.items[0..rem], self.buf.items[n..]);
        }
        self.buf.items.len = rem;
    }

    fn parseEscape(self: *InputParser) !?InputEvent {
        const data = self.buf.items;
        if (data.len == 1) {
            // Standalone Escape
            self.consume(1);
            return .{ .key = .{ .code = .escape } };
        }

        const b1 = data[1];
        if (b1 == '[') {
            return self.parseCsi();
        }
        if (b1 == 'O') {
            // SS3 (e.g. F1..F4 or Home/End)
            if (data.len < 3) return null;
            const b2 = data[2];
            self.consume(3);
            const code: KeyCode = switch (b2) {
                'P' => .{ .f = 1 },
                'Q' => .{ .f = 2 },
                'R' => .{ .f = 3 },
                'S' => .{ .f = 4 },
                'H' => .home,
                'F' => .end,
                'A' => .up,
                'B' => .down,
                'C' => .right,
                'D' => .left,
                else => return null,
            };
            return .{ .key = .{ .code = code } };
        }

        // Alt + key (`\x1b` + byte/UTF-8)
        if (b1 < 0x20) {
            self.consume(2);
            var ev = decodeControlByte(b1);
            ev.mods.alt = true;
            return .{ .key = ev };
        }
        if (b1 == 0x7f) {
            self.consume(2);
            return .{ .key = .{ .code = .backspace, .mods = .{ .alt = true } } };
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b1) catch {
            self.consume(2);
            return .{ .key = .{ .code = .{ .char = b1 }, .mods = .{ .alt = true } } };
        };
        if (data.len < 1 + seq_len) return null;
        const cp = std.unicode.utf8Decode(data[1 .. 1 + seq_len]) catch {
            self.consume(2);
            return null;
        };
        self.consume(1 + seq_len);
        return .{ .key = .{ .code = .{ .char = cp }, .mods = .{ .alt = true } } };
    }

    fn parseCsi(self: *InputParser) !?InputEvent {
        const data = self.buf.items;
        // Find final byte in 0x40..0x7E
        var end: usize = 2;
        while (end < data.len) : (end += 1) {
            const c = data[end];
            if (c >= 0x40 and c <= 0x7E) break;
        }
        if (end >= data.len) {
            // Incomplete CSI sequence; if absurdly long, discard ESC
            if (data.len > 64) {
                self.consume(1);
                return .{ .key = .{ .code = .escape } };
            }
            return null;
        }

        const params = data[2..end];
        const final = data[end];
        const total_len = end + 1;

        // Focus events
        if (params.len == 0 and final == 'I') {
            self.consume(total_len);
            return .focus_in;
        }
        if (params.len == 0 and final == 'O') {
            self.consume(total_len);
            return .focus_out;
        }

        // SGR Mouse: `CSI < button ; col ; row M/m`
        if (params.len > 0 and params[0] == '<' and (final == 'M' or final == 'm')) {
            const ev = parseSgrMouse(params[1..], final == 'm');
            self.consume(total_len);
            if (ev) |m| return .{ .mouse = m };
            return null;
        }

        // Bracketed paste start: `CSI 200 ~`
        if (final == '~' and std.mem.eql(u8, params, "200")) {
            self.consume(total_len);
            self.in_paste = true;
            self.paste_buf.clearRetainingCapacity();
            return try self.next();
        }

        // Kitty Keyboard Protocol: `CSI key[:shifted[:base]] [; mods[:event_type]] u`
        if (final == 'u') {
            const ev = parseKittyKey(params);
            self.consume(total_len);
            if (ev) |k| return .{ .key = k };
            return null;
        }

        // Functional / Arrow keys: `CSI [num] [; mods] <final>`
        const ev = parseCsiFunctional(params, final);
        self.consume(total_len);
        if (ev) |k| return .{ .key = k };
        return null;
    }
};

fn decodeControlByte(b: u8) KeyEvent {
    return switch (b) {
        '\r', '\n' => .{ .code = .enter },
        '\t' => .{ .code = .tab },
        0x08 => .{ .code = .backspace },
        0x00 => .{ .code = .{ .char = ' ' }, .mods = .{ .ctrl = true } },
        else => .{ .code = .{ .char = b + 'a' - 1 }, .mods = .{ .ctrl = true } },
    };
}

fn parseKittyKey(params: []const u8) ?KeyEvent {
    // Split on ';' into key_part and optional mod_part
    var semi = std.mem.splitScalar(u8, params, ';');
    const key_part = semi.next() orelse return null;
    const mod_part = semi.next();

    // Check event_type in mod_part (`mods:event_type`); ignore key release (event_type == 3)
    var mods: Modifiers = .none;
    if (mod_part) |mp| {
        var colon = std.mem.splitScalar(u8, mp, ':');
        const m_str = colon.next() orelse "";
        const ev_str = colon.next();
        if (ev_str) |es| {
            const ev_type = std.fmt.parseInt(u32, es, 10) catch 1;
            if (ev_type == 3) return null; // ignore release
        }
        if (m_str.len > 0) {
            const m_val = std.fmt.parseInt(u32, m_str, 10) catch 1;
            mods = Modifiers.fromKittyBits(m_val);
        }
    }

    // Parse `unicode-key-code[:shifted-key[:base-layout-key]]`
    var kcolon = std.mem.splitScalar(u8, key_part, ':');
    const primary_str = kcolon.next() orelse return null;
    const shifted_str = kcolon.next();

    const primary = std.fmt.parseInt(u32, primary_str, 10) catch return null;
    const shifted: ?u32 = if (shifted_str) |ss| (if (ss.len > 0) (std.fmt.parseInt(u32, ss, 10) catch null) else null) else null;

    // Special Kitty / ASCII functional codes
    const code: KeyCode = switch (primary) {
        27 => .escape,
        13, 57414 => .enter,
        9 => .tab,
        127 => .backspace,
        57348 => .insert,
        57349 => .delete,
        57350 => .left,
        57351 => .right,
        57352 => .up,
        57353 => .down,
        57354 => .page_up,
        57355 => .page_down,
        57356 => .home,
        57357 => .end,
        57364...57375 => .{ .f = @intCast(primary - 57363) },
        // Modifier-only key presses (57441..57454): ignore
        57441...57454 => return null,
        else => blk: {
            // If Shift is pressed and no Ctrl/Alt/Super, prefer the shifted codepoint
            // so e.g. Shift+a gives 'A' and Shift+; gives ':' cleanly!
            const effective = if (mods.shift and !mods.ctrl and !mods.alt and !mods.super)
                (shifted orelse if (primary >= 'a' and primary <= 'z') primary - 32 else primary)
            else
                primary;
            if (effective > 0x10FFFF) return null;
            break :blk .{ .char = @intCast(effective) };
        },
    };

    return .{ .code = code, .mods = mods };
}

fn parseCsiFunctional(params: []const u8, final: u8) ?KeyEvent {
    var semi = std.mem.splitScalar(u8, params, ';');
    const p1_str = semi.next() orelse "";
    const p2_str = semi.next();

    var mods: Modifiers = .none;
    if (p2_str) |m_str| {
        var colon = std.mem.splitScalar(u8, m_str, ':');
        const m_only = colon.next() orelse "";
        if (colon.next()) |es| {
            if ((std.fmt.parseInt(u32, es, 10) catch 1) == 3) return null;
        }
        const m_val = std.fmt.parseInt(u32, m_only, 10) catch 1;
        mods = Modifiers.fromKittyBits(m_val);
    }

    const code: KeyCode = switch (final) {
        'A' => .up,
        'B' => .down,
        'C' => .right,
        'D' => .left,
        'H' => .home,
        'F' => .end,
        'P' => .{ .f = 1 },
        'Q' => .{ .f = 2 },
        'R' => .{ .f = 3 },
        'S' => .{ .f = 4 },
        'Z' => blk: {
            mods.shift = true;
            break :blk .tab;
        },
        '~' => blk: {
            const num = std.fmt.parseInt(u32, p1_str, 10) catch return null;
            break :blk switch (num) {
                1, 7 => .home,
                2 => .insert,
                3 => .delete,
                4, 8 => .end,
                5 => .page_up,
                6 => .page_down,
                11...15 => .{ .f = @intCast(num - 10) },
                17...21 => .{ .f = @intCast(num - 11) },
                23...24 => .{ .f = @intCast(num - 12) },
                else => return null,
            };
        },
        else => return null,
    };
    return .{ .code = code, .mods = mods };
}

fn parseSgrMouse(params: []const u8, is_release: bool) ?MouseEvent {
    var it = std.mem.splitScalar(u8, params, ';');
    const b_val = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    const x_val = std.fmt.parseInt(u16, it.next() orelse return null, 10) catch return null;
    const y_val = std.fmt.parseInt(u16, it.next() orelse return null, 10) catch return null;

    const mods = Modifiers{
        .shift = (b_val & 4) != 0,
        .alt = (b_val & 8) != 0,
        .ctrl = (b_val & 16) != 0,
    };
    const is_motion = (b_val & 32) != 0;
    const is_wheel = (b_val & 64) != 0;
    const btn: u8 = @intCast(b_val & 3);

    const kind: MouseKind = if (is_wheel)
        (if (btn == 0) .scroll_up else .scroll_down)
    else if (is_release)
        .release
    else if (is_motion)
        .drag
    else
        .press;

    return .{
        .kind = kind,
        .button = btn,
        .row = if (y_val > 0) y_val - 1 else 0,
        .col = if (x_val > 0) x_val - 1 else 0,
        .mods = mods,
    };
}

// =============================================================================
// Unit Tests
// =============================================================================

test "InputParser decodes Kitty Keyboard Protocol sequences" {
    const alloc = std.testing.allocator;
    var p = InputParser.init(alloc);
    defer p.deinit();

    // Ctrl+i (distinguishable from Tab!), Shift+; -> ':', Esc, Alt+x, Ctrl+x
    try p.feed("\x1b[105;5u\x1b[59:58;2u\x1b[27u\x1b[120;3u\x1b[120;5u");

    const e1 = (try p.next()).?.key;
    try std.testing.expect(e1.isCtrl('i'));

    const e2 = (try p.next()).?.key;
    try std.testing.expectEqual(KeyCode{ .char = ':' }, e2.code);
    try std.testing.expect(e2.mods.shift);

    const e3 = (try p.next()).?.key;
    try std.testing.expectEqual(KeyCode.escape, e3.code);

    const e4 = (try p.next()).?.key;
    try std.testing.expect(e4.isAlt('x'));

    const e5 = (try p.next()).?.key;
    try std.testing.expect(e5.isCtrl('x'));
}

test "InputParser decodes SGR mouse and bracketed paste" {
    const alloc = std.testing.allocator;
    var p = InputParser.init(alloc);
    defer p.deinit();

    try p.feed("\x1b[<64;10;5M\x1b[200~hello world\x1b[201~");

    const m = (try p.next()).?.mouse;
    try std.testing.expectEqual(MouseKind.scroll_up, m.kind);
    try std.testing.expectEqual(@as(u16, 4), m.row);
    try std.testing.expectEqual(@as(u16, 9), m.col);

    const paste = (try p.next()).?.paste;
    try std.testing.expectEqualStrings("hello world", paste);
}
