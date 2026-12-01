const std = @import("std");
const Allocator = std.mem.Allocator;

/// Kitty Graphics Protocol spec chunk size: non-final base64 chunks must be <= 4096 bytes and a multiple of 4.
pub const MAX_CHUNK_B64: usize = 4096;

pub const ImageFormat = enum {
    png,
    jpeg,
    gif,
    webp,
    bmp,
    svg,

    pub fn label(self: ImageFormat) []const u8 {
        return switch (self) {
            .png => "PNG",
            .jpeg => "JPEG",
            .gif => "GIF",
            .webp => "WEBP",
            .bmp => "BMP",
            .svg => "SVG",
        };
    }
};

pub const Dimensions = struct {
    width: u32,
    height: u32,
};

pub const PlacementRect = struct {
    row: u16, // 0-based screen row
    col: u16, // 0-based screen col
    cols: u16, // width in terminal cells
    rows: u16, // height in terminal cells

    pub fn eql(a: PlacementRect, b: PlacementRect) bool {
        return a.row == b.row and a.col == b.col and a.cols == b.cols and a.rows == b.rows;
    }
};

pub const LoadedImage = struct {
    id: u32,
    path: []u8,
    format: ImageFormat,
    png_bytes: []u8, // PNG payload transmitted via Kitty Graphics Protocol (`f=100`)
    width: u32,
    height: u32,
    orig_size_bytes: usize,
    zoom_pct: u16 = 100, // 25..200; 100 = fit inside available box

    pub fn deinit(self: *LoadedImage, allocator: Allocator) void {
        allocator.free(self.path);
        allocator.free(self.png_bytes);
    }
};

pub fn detectFormatFromPath(path: []const u8) ?ImageFormat {
    const ext = std.fs.path.extension(path);
    if (ext.len < 4) return null;
    if (std.ascii.eqlIgnoreCase(ext, ".png")) return .png;
    if (std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg")) return .jpeg;
    if (std.ascii.eqlIgnoreCase(ext, ".gif")) return .gif;
    if (std.ascii.eqlIgnoreCase(ext, ".webp")) return .webp;
    if (std.ascii.eqlIgnoreCase(ext, ".bmp")) return .bmp;
    if (std.ascii.eqlIgnoreCase(ext, ".svg")) return .svg;
    return null;
}

pub fn isPngBytes(bytes: []const u8) bool {
    return bytes.len >= 24 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n");
}

/// Pure-Zig zero-dependency image header parser for exact aspect-ratio calculation.
pub fn parseDimensions(bytes: []const u8, fmt: ImageFormat) ?Dimensions {
    switch (fmt) {
        .png => {
            if (!isPngBytes(bytes)) return null;
            if (!std.mem.eql(u8, bytes[12..16], "IHDR")) return null;
            const w = std.mem.readInt(u32, bytes[16..20], .big);
            const h = std.mem.readInt(u32, bytes[20..24], .big);
            if (w == 0 or h == 0) return null;
            return .{ .width = w, .height = h };
        },
        .gif => {
            if (bytes.len < 10) return null;
            if (!std.mem.eql(u8, bytes[0..6], "GIF87a") and !std.mem.eql(u8, bytes[0..6], "GIF89a")) return null;
            const w = std.mem.readInt(u16, bytes[6..8], .little);
            const h = std.mem.readInt(u16, bytes[8..10], .little);
            if (w == 0 or h == 0) return null;
            return .{ .width = w, .height = h };
        },
        .bmp => {
            if (bytes.len < 26 or bytes[0] != 'B' or bytes[1] != 'M') return null;
            const w_raw = std.mem.readInt(i32, bytes[18..22], .little);
            const h_raw = std.mem.readInt(i32, bytes[22..26], .little);
            const w: u32 = @intCast(@abs(w_raw));
            const h: u32 = @intCast(@abs(h_raw));
            if (w == 0 or h == 0) return null;
            return .{ .width = w, .height = h };
        },
        .jpeg => {
            if (bytes.len < 4 or bytes[0] != 0xFF or bytes[1] != 0xD8) return null;
            var i: usize = 2;
            while (i + 4 < bytes.len) {
                while (i < bytes.len and bytes[i] != 0xFF) : (i += 1) {}
                while (i < bytes.len and bytes[i] == 0xFF) : (i += 1) {}
                if (i >= bytes.len) break;
                const marker = bytes[i];
                i += 1;
                if (marker == 0xD9 or marker == 0xDA) break;
                if (i + 2 > bytes.len) break;
                const seg_len = std.mem.readInt(u16, bytes[i..][0..2], .big);
                if (seg_len < 2 or i + seg_len > bytes.len) break;
                // SOF0..SOF3 (baseline/extended/progressive/lossless)
                if ((marker >= 0xC0 and marker <= 0xC3) and seg_len >= 7) {
                    const h = std.mem.readInt(u16, bytes[i + 3 ..][0..2], .big);
                    const w = std.mem.readInt(u16, bytes[i + 5 ..][0..2], .big);
                    if (w > 0 and h > 0) return .{ .width = w, .height = h };
                }
                i += seg_len;
            }
            return null;
        },
        .webp => {
            if (bytes.len < 30 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WEBP")) return null;
            const chunk = bytes[12..16];
            if (std.mem.eql(u8, chunk, "VP8X")) {
                const w: u32 = (@as(u32, bytes[24]) | (@as(u32, bytes[25]) << 8) | (@as(u32, bytes[26]) << 16)) + 1;
                const h: u32 = (@as(u32, bytes[27]) | (@as(u32, bytes[28]) << 8) | (@as(u32, bytes[29]) << 16)) + 1;
                return .{ .width = w, .height = h };
            } else if (std.mem.eql(u8, chunk, "VP8 ") and bytes.len >= 30) {
                const w = std.mem.readInt(u16, bytes[26..28], .little) & 0x3FFF;
                const h = std.mem.readInt(u16, bytes[28..30], .little) & 0x3FFF;
                if (w > 0 and h > 0) return .{ .width = w, .height = h };
            } else if (std.mem.eql(u8, chunk, "VP8L") and bytes.len >= 25) {
                const bits = std.mem.readInt(u32, bytes[21..25], .little);
                const w = (bits & 0x3FFF) + 1;
                const h = ((bits >> 14) & 0x3FFF) + 1;
                return .{ .width = w, .height = h };
            }
            return null;
        },
        .svg => return null,
    }
}

/// Load an image from disk into a Kitty-ready PNG payload.
/// PNG files are read directly with zero external tools; JPEG/WebP/GIF/BMP/SVG
/// are transcoded to PNG via available CLI converters (`magick`, `convert`, `ffmpeg`, `rsvg-convert`, `python3`).
pub fn loadImage(allocator: Allocator, io: std.Io, abs_path: []const u8, id: u32) !LoadedImage {
    const fmt = detectFormatFromPath(abs_path) orelse return error.UnsupportedImageFormat;
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, abs_path, allocator, .limited(64 * 1024 * 1024));
    const orig_len = raw.len;

    if (isPngBytes(raw)) {
        const dims = parseDimensions(raw, .png) orelse Dimensions{ .width = 640, .height = 480 };
        return .{
            .id = id,
            .path = try allocator.dupe(u8, abs_path),
            .format = fmt,
            .png_bytes = raw,
            .width = dims.width,
            .height = dims.height,
            .orig_size_bytes = orig_len,
        };
    }

    // Non-PNG format: keep parsed dims if available, then transcode to PNG
    const fallback_dims = parseDimensions(raw, fmt);
    allocator.free(raw);

    const png_bytes = try transcodeToPng(allocator, io, abs_path, fmt);
    errdefer allocator.free(png_bytes);
    const dims = parseDimensions(png_bytes, .png) orelse fallback_dims orelse Dimensions{ .width = 640, .height = 480 };
    return .{
        .id = id,
        .path = try allocator.dupe(u8, abs_path),
        .format = fmt,
        .png_bytes = png_bytes,
        .width = dims.width,
        .height = dims.height,
        .orig_size_bytes = orig_len,
    };
}

fn transcodeToPng(allocator: Allocator, io: std.Io, abs_path: []const u8, fmt: ImageFormat) ![]u8 {
    // 1. SVG via `rsvg-convert` first if available
    if (fmt == .svg) {
        if (tryRunPngCmd(allocator, io, &.{ "rsvg-convert", "-f", "png", abs_path })) |png| return png;
    }
    // 2. ImageMagick (`magick` / `convert`)
    if (tryRunPngCmd(allocator, io, &.{ "magick", abs_path, "png:-" })) |png| return png;
    if (tryRunPngCmd(allocator, io, &.{ "convert", abs_path, "png:-" })) |png| return png;
    // 3. ffmpeg
    if (tryRunPngCmd(allocator, io, &.{ "ffmpeg", "-v", "error", "-i", abs_path, "-frames:v", "1", "-f", "image2pipe", "-vcodec", "png", "-" })) |png| return png;
    // 4. Python Pillow fallback
    if (tryRunPngCmd(allocator, io, &.{
        "python3",
        "-c",
        "import sys,io; from PIL import Image; im=Image.open(sys.argv[1]); b=io.BytesIO(); im.save(b,'PNG'); sys.stdout.buffer.write(b.getvalue())",
        abs_path,
    })) |png| return png;

    return error.ImageTranscoderUnavailable;
}

fn tryRunPngCmd(allocator: Allocator, io: std.Io, argv: []const []const u8) ?[]u8 {
    const res = std.process.run(allocator, io, .{
        .argv = argv,
        .stdout_limit = .limited(64 * 1024 * 1024),
        .stderr_limit = .limited(256 * 1024),
    }) catch return null;
    allocator.free(res.stderr);
    const ok = switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (ok and isPngBytes(res.stdout)) {
        return res.stdout;
    }
    allocator.free(res.stdout);
    return null;
}

/// Compute a centered, aspect-ratio-preserving cell rectangle inside `(box_row, box_col, box_rows, box_cols)`.
pub fn computePlacement(
    img_w: u32,
    img_h: u32,
    box_row: u16,
    box_col: u16,
    box_rows: u16,
    box_cols: u16,
    win_cols: u16,
    win_rows: u16,
    win_xpixel: u16,
    win_ypixel: u16,
    zoom_pct: u16,
) PlacementRect {
    if (box_rows == 0 or box_cols == 0 or img_w == 0 or img_h == 0) {
        return .{ .row = box_row, .col = box_col, .cols = 1, .rows = 1 };
    }

    const cell_w: f64 = if (win_xpixel > 0 and win_cols > 0)
        @as(f64, @floatFromInt(win_xpixel)) / @as(f64, @floatFromInt(win_cols))
    else
        10.0;
    const cell_h: f64 = if (win_ypixel > 0 and win_rows > 0)
        @as(f64, @floatFromInt(win_ypixel)) / @as(f64, @floatFromInt(win_rows))
    else
        20.0;

    const max_px_w = @as(f64, @floatFromInt(box_cols)) * cell_w;
    const max_px_h = @as(f64, @floatFromInt(box_rows)) * cell_h;
    const iw = @as(f64, @floatFromInt(img_w));
    const ih = @as(f64, @floatFromInt(img_h));

    // Scale to fit inside box (never upscale tiny icons unless zoom > 100%, or scale cleanly to fit)
    const fit_scale = @min(max_px_w / iw, max_px_h / ih);
    const base_scale = @min(fit_scale, 1.0);
    const zoom_f = @as(f64, @floatFromInt(std.math.clamp(zoom_pct, 25, 400))) / 100.0;
    const final_scale = @min(base_scale * zoom_f, fit_scale);

    const disp_px_w = @max(iw * final_scale, cell_w);
    const disp_px_h = @max(ih * final_scale, cell_h);

    const target_cols: u16 = std.math.clamp(@as(u16, @intFromFloat(@round(disp_px_w / cell_w))), 1, box_cols);
    const target_rows: u16 = std.math.clamp(@as(u16, @intFromFloat(@round(disp_px_h / cell_h))), 1, box_rows);

    const pad_col = (box_cols - target_cols) / 2;
    const pad_row = (box_rows - target_rows) / 2;

    return .{
        .row = box_row + pad_row,
        .col = box_col + pad_col,
        .cols = target_cols,
        .rows = target_rows,
    };
}

// =============================================================================
// Kitty Graphics Protocol Escape Sequence Encoders (`APC G ... ST`)
// =============================================================================

/// Delete all Kitty graphics images and placements quietly (`q=2` suppresses terminal responses).
pub fn appendDeleteAll(allocator: Allocator, out: *std.ArrayList(u8)) !void {
    try out.appendSlice(allocator, "\x1b_Ga=d,d=a,q=2\x1b\\");
}

/// Delete a specific Kitty image ID quietly.
pub fn appendDeleteImage(allocator: Allocator, out: *std.ArrayList(u8), image_id: u32) !void {
    var buf: [64]u8 = undefined;
    const seq = std.fmt.bufPrint(&buf, "\x1b_Ga=d,d=i,i={d},q=2\x1b\\", .{image_id}) catch return;
    try out.appendSlice(allocator, seq);
}

/// Transmit and display a PNG payload at `rect` using Kitty Graphics Protocol chunked direct transfer (`t=d,f=100,C=1,q=2`).
pub fn appendTransmitAndDisplayPng(
    allocator: Allocator,
    out: *std.ArrayList(u8),
    image_id: u32,
    png_bytes: []const u8,
    rect: PlacementRect,
) !void {
    try appendTransmitAndDisplay(allocator, out, image_id, 100, 0, 0, png_bytes, rect);
}

/// Transmit and display raw 32-bit RGBA pixel data (`f=32,s=<w>,v=<h>`) at `rect`.
pub fn appendTransmitAndDisplayRgba(
    allocator: Allocator,
    out: *std.ArrayList(u8),
    image_id: u32,
    width: u32,
    height: u32,
    rgba_bytes: []const u8,
    rect: PlacementRect,
) !void {
    try appendTransmitAndDisplay(allocator, out, image_id, 32, width, height, rgba_bytes, rect);
}

fn appendTransmitAndDisplay(
    allocator: Allocator,
    out: *std.ArrayList(u8),
    image_id: u32,
    fmt_code: u32,
    px_w: u32,
    px_h: u32,
    payload: []const u8,
    rect: PlacementRect,
) !void {
    if (payload.len == 0) return;

    // Position cursor at top-left of placement rectangle (1-based CUP)
    var cup_buf: [32]u8 = undefined;
    const cup = std.fmt.bufPrint(&cup_buf, "\x1b[{d};{d}H", .{ rect.row + 1, rect.col + 1 }) catch return;
    try out.appendSlice(allocator, cup);

    const encoder = std.base64.standard.Encoder;
    const total_b64 = encoder.calcSize(payload.len);
    const b64 = try allocator.alloc(u8, total_b64);
    defer allocator.free(b64);
    _ = encoder.encode(b64, payload);

    var off: usize = 0;
    var first = true;
    while (off < b64.len) {
        const remaining = b64.len - off;
        const chunk_len = @min(remaining, MAX_CHUNK_B64);
        const more: u8 = if (off + chunk_len < b64.len) 1 else 0;
        const chunk = b64[off .. off + chunk_len];

        var hdr_buf: [160]u8 = undefined;
        const hdr = if (first) blk: {
            if (fmt_code == 32) {
                break :blk std.fmt.bufPrint(
                    &hdr_buf,
                    "\x1b_Ga=T,f=32,s={d},v={d},t=d,i={d},p=1,c={d},r={d},C=1,q=2,m={d};",
                    .{ px_w, px_h, image_id, rect.cols, rect.rows, more },
                ) catch return;
            }
            break :blk std.fmt.bufPrint(
                &hdr_buf,
                "\x1b_Ga=T,f={d},t=d,i={d},p=1,c={d},r={d},C=1,q=2,m={d};",
                .{ fmt_code, image_id, rect.cols, rect.rows, more },
            ) catch return;
        } else (std.fmt.bufPrint(&hdr_buf, "\x1b_Gm={d};", .{more}) catch return);

        try out.appendSlice(allocator, hdr);
        try out.appendSlice(allocator, chunk);
        try out.appendSlice(allocator, "\x1b\\");

        off += chunk_len;
        first = false;
    }
}

/// Extract an image path from a line around `byte_col` (`.mt` `![[img.png|width]]`,
/// Markdown `![alt](path.png)`, quoted `"path.png"`, or bare token).
pub fn extractImagePathInLine(line: []const u8, byte_col: usize) ?[]const u8 {
    if (line.len == 0) return null;

    // 0. Embedded image link `![[path.png]]` or `![[path.png|300]]`
    {
        var search_from: usize = 0;
        var first_obs: ?[]const u8 = null;
        while (std.mem.indexOfPos(u8, line, search_from, "![[")) |start| {
            const p_start = start + 3;
            const p_end = std.mem.indexOfPos(u8, line, p_start, "]]") orelse break;
            const inner = line[p_start..p_end];
            const path_part = if (std.mem.indexOfScalar(u8, inner, '|')) |bar| inner[0..bar] else inner;
            const trimmed = std.mem.trim(u8, path_part, " \t");
            if (detectFormatFromPath(trimmed) != null) {
                if (byte_col >= start and byte_col <= p_end + 2) return trimmed;
                if (first_obs == null) first_obs = trimmed;
            }
            search_from = p_end + 2;
        }
        if (first_obs) |obs| return obs;
    }

    // 1. Markdown image `![...](path)` anywhere on line (preferring one containing byte_col)
    var search_from: usize = 0;
    var first_md: ?[]const u8 = null;
    while (std.mem.indexOfPos(u8, line, search_from, "](")) |mid| {
        const p_start = mid + 2;
        const p_end = std.mem.indexOfScalarPos(u8, line, p_start, ')') orelse break;
        const raw = std.mem.trim(u8, line[p_start..p_end], " \t\"'<>");
        // Strip optional title after whitespace
        const path_only = if (std.mem.indexOfAny(u8, raw, " \t")) |sp| raw[0..sp] else raw;
        if (detectFormatFromPath(path_only) != null) {
            if (byte_col >= mid -| 16 and byte_col <= p_end + 1) return path_only;
            if (first_md == null) first_md = path_only;
        }
        search_from = p_end + 1;
    }

    // 2. Token under cursor delimited by quotes/parens/whitespace
    const col = @min(byte_col, line.len - 1);
    var s = col;
    while (s > 0 and !isPathDelim(line[s - 1])) : (s -= 1) {}
    var e = col;
    while (e < line.len and !isPathDelim(line[e])) : (e += 1) {}
    if (e > s) {
        const tok = std.mem.trim(u8, line[s..e], ".,;:<>");
        if (detectFormatFromPath(tok) != null) return tok;
    }

    // 3. Fallback: first Markdown image on the line
    if (first_md) |m| return m;

    // 4. Fallback: scan quoted strings on the line for any image path
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] == '"' or line[i] == '\'') {
            const q = line[i];
            if (std.mem.indexOfScalarPos(u8, line, i + 1, q)) |close| {
                const candidate = line[i + 1 .. close];
                if (detectFormatFromPath(candidate) != null) return candidate;
                i = close;
            }
        }
    }
    return null;
}

fn isPathDelim(c: u8) bool {
    return c == ' ' or c == '\t' or c == '"' or c == '\'' or c == '(' or c == ')' or c == '[' or c == ']' or c == '<' or c == '>' or c == '`' or c == '\r';
}

// =============================================================================
// Unit Tests
// =============================================================================

test "Kitty Graphics PNG header parsing, chunked encoding, and delete sequences" {
    const alloc = std.testing.allocator;

    // Minimal valid 1x1 red PNG (68 bytes)
    const tiny_png = [_]u8{
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, // PNG sig
        0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, // IHDR
        0x00, 0x00, 0x01, 0x40, // width = 320
        0x00, 0x00, 0x00, 0xF0, // height = 240
        0x08, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    };

    const dims = parseDimensions(&tiny_png, .png).?;
    try std.testing.expectEqual(@as(u32, 320), dims.width);
    try std.testing.expectEqual(@as(u32, 240), dims.height);

    // Placement math preserves 4:3 aspect ratio with 10x20 cells
    const rect = computePlacement(320, 240, 1, 0, 20, 80, 80, 24, 800, 480, 100);
    try std.testing.expectEqual(@as(u16, 32), rect.cols);
    try std.testing.expectEqual(@as(u16, 12), rect.rows);

    // Encode single-chunk PNG sequence
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try appendTransmitAndDisplayPng(alloc, &out, 7, &tiny_png, rect);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b_Ga=T,f=100,t=d,i=7,p=1,c=32,r=12,C=1,q=2,m=0;") != null);
    try std.testing.expect(std.mem.endsWith(u8, out.items, "\x1b\\"));

    // Multi-chunk encoding (> 4096 base64 bytes -> > 3072 raw bytes)
    const big_payload = try alloc.alloc(u8, 4000);
    defer alloc.free(big_payload);
    @memset(big_payload, 0x42);

    out.clearRetainingCapacity();
    try appendTransmitAndDisplayPng(alloc, &out, 9, big_payload, rect);
    try std.testing.expect(std.mem.indexOf(u8, out.items, ",m=1;") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b_Gm=0;") != null);

    // Delete sequence
    out.clearRetainingCapacity();
    try appendDeleteAll(alloc, &out);
    try std.testing.expectEqualStrings("\x1b_Ga=d,d=a,q=2\x1b\\", out.items);
}

test "Kitty Graphics image path extraction from Markdown and code lines" {
    try std.testing.expectEqualStrings("docs/arch.png", extractImagePathInLine("See ![diagram](docs/arch.png) for details", 10).?);
    try std.testing.expectEqualStrings("assets/logo.webp", extractImagePathInLine("const icon = \"assets/logo.webp\";", 18).?);
    try std.testing.expectEqualStrings("shot.JPG", extractImagePathInLine("open shot.JPG now", 6).?);
    try std.testing.expectEqual(@as(?[]const u8, null), extractImagePathInLine("const x = 42;", 5));
}
