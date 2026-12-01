const std = @import("std");
const Buffer = @import("buffer.zig").Buffer;
const terminal = @import("terminal.zig");
const Renderer = @import("renderer.zig").Renderer;
const theme_mod = @import("theme.zig");
const ts = @import("treesitter.zig");
const fff = @import("fff.zig");
const Editor = @import("editor.zig").Editor;

const version = "0.1.0";

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;

    var force_libghostty = false;
    var run_bench = false;
    var relative_numbers = false;
    var chosen_theme: *const theme_mod.Theme = &theme_mod.nord;
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(alloc);

    var args_it = try init.minimal.args.iterateAllocator(alloc);
    defer args_it.deinit();
    _ = args_it.next(); // skip argv[0]

    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try printHelp(io);
            return;
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-v")) {
            try std.Io.File.stdout().writeStreamingAll(io, "cim " ++ version ++ " (Zig 0.16 · libghostty · Tree-sitter · LSP · fff)\n");
            return;
        } else if (std.mem.eql(u8, arg, "--force-libghostty")) {
            force_libghostty = true;
        } else if (std.mem.eql(u8, arg, "--relative-numbers") or std.mem.eql(u8, arg, "--rnu")) {
            relative_numbers = true;
        } else if (std.mem.eql(u8, arg, "--no-relative-numbers") or std.mem.eql(u8, arg, "--nornu")) {
            relative_numbers = false;
        } else if (std.mem.eql(u8, arg, "--bench")) {
            run_bench = true;
        } else if (std.mem.eql(u8, arg, "--theme")) {
            if (args_it.next()) |tname| {
                if (theme_mod.findByName(tname)) |t| {
                    chosen_theme = t;
                } else {
                    try std.Io.File.stderr().writeStreamingAll(io, "Unknown theme. Available: nord, nord-light, tokyo-night, catppuccin-mocha, gruvbox-dark, kanagawa\n");
                    std.process.exit(1);
                }
            }
        } else {
            try files.append(alloc, arg);
        }
    }

    if (run_bench) {
        try runBenchmarks(alloc, io);
        return;
    }

    // Initialize libghostty-only terminal
    var term = terminal.Terminal.init(init.environ_map, force_libghostty) catch |err| switch (err) {
        error.UnsupportedTerminal => {
            try std.Io.File.stderr().writeStreamingAll(io,
                \\cim: unsupported terminal detected.
                \\
                \\cim is designed exclusively for terminals built with libghostty (e.g. Ghostty),
                \\relying natively on the Kitty Keyboard Protocol, Synchronized Output (DEC 2026),
                \\Grapheme Cluster Mode (DEC 2027), 24-bit Truecolor, and RGB undercurls (4:3 / 58).
                \\
                \\Run cim inside Ghostty or a libghostty-based terminal, or pass --force-libghostty
                \\if your custom libghostty frontend reports a custom XTVERSION.
                \\
            );
            std.process.exit(1);
        },
        error.NotATty => {
            try std.Io.File.stderr().writeStreamingAll(io, "cim: stdin/stdout must be a TTY (use --bench to run performance benchmarks).\n");
            std.process.exit(1);
        },
        else => return err,
    };
    defer term.deinit();

    var ed = try Editor.init(alloc, io, init.environ_map, term.size.rows, term.size.cols, chosen_theme);
    defer ed.deinit();
    ed.relative_line_numbers = relative_numbers;

    for (files.items) |f| {
        try ed.openFile(f, null, null);
    }

    try ed.run(&term);
}

fn printHelp(io: std.Io) !void {
    const help =
        \\cim — blazing-fast modal text editor in Zig for libghostty terminals
        \\
        \\USAGE:
        \\  cim [OPTIONS] [FILE[:LINE[:COL]] ...]
        \\
        \\OPTIONS:
        \\  --theme <NAME>        Theme: nord (default), nord-light, tokyo-night,
        \\                        catppuccin-mocha, gruvbox-dark, kanagawa
        \\  --relative-numbers    Enable hybrid relative line numbers (alias: --rnu)
        \\  --force-libghostty    Bypass libghostty XTVERSION/env check
        \\  --bench               Run buffer, Tree-sitter, fff, and renderer benchmarks
        \\  -v, --version         Print version
        \\  -h, --help            Show help
        \\
        \\KEYBINDINGS:
        \\  Vim Modes             Normal, Insert, Visual (v/V), Replace (R), counts, text objects
        \\  Emacs Minibuffer      C-x C-f / Space f (fff file picker), C-x g / Space g (fff grep),
        \\                        C-x b / Space b (buffers), M-x (commands), Space t (theme)
        \\  Vim Quickfix List     :copen, :cclose, ]q / :cn, [q / :cp, :grep, :make, :qflsp
        \\  LSP                   gd (definition), gr (references -> quickfix), K (hover),
        \\                        ]d / [d (diagnostics), C-n in Insert (completion)
        \\
    ;
    try std.Io.File.stdout().writeStreamingAll(io, help);
}

/// Microbenchmark suite measuring raw throughput of cim's core subsystems.
fn runBenchmarks(alloc: std.mem.Allocator, io: std.Io) !void {
    const stdout = std.Io.File.stdout();
    try stdout.writeStreamingAll(io, "cim performance benchmarks\n--------------------------\n");

    // 1. Buffer SIMD load + 100,000 sequential edits + O(1) line lookups
    var sample: std.ArrayList(u8) = .empty;
    defer sample.deinit(alloc);
    const sample_line = "pub fn fastEdit(allocator: std.mem.Allocator, idx: usize) !u64 { return idx * 42; }\n";
    for (0..100_000) |_| {
        try sample.appendSlice(alloc, sample_line);
    }

    const t0 = std.Io.Clock.awake.now(io);
    var buf = try Buffer.initFromSlice(alloc, sample.items);
    defer buf.deinit();
    const t1 = std.Io.Clock.awake.now(io);
    const load_ns = t0.durationTo(t1).nanoseconds;
    const mb_per_sec = (@as(f64, @floatFromInt(sample.items.len)) / (1024.0 * 1024.0)) / (@as(f64, @floatFromInt(@max(load_ns, 1))) / 1e9);

    var out: [256]u8 = undefined;
    var s = std.fmt.bufPrint(&out, "1. GapBuffer SIMD load ({d} MB, {d} lines): {d:.2} ms ({d:.0} MB/s)\n", .{
        sample.items.len / (1024 * 1024),
        buf.lineCount(),
        @as(f64, @floatFromInt(load_ns)) / 1e6,
        mb_per_sec,
    }) catch "";
    try stdout.writeStreamingAll(io, s);

    // 100k typing edits in middle of 8.4MB buffer
    const mid = buf.lineStart(50_000);
    const t2 = std.Io.Clock.awake.now(io);
    for (0..100_000) |i| {
        const ch = [1]u8{if (i % 64 == 63) '\n' else 'a'};
        try buf.insert(mid + i, &ch, mid + i);
    }
    const t3 = std.Io.Clock.awake.now(io);
    const edit_ns = t2.durationTo(t3).nanoseconds;
    s = std.fmt.bufPrint(&out, "2. 100,000 mid-file edits (w/ line index + undo): {d:.2} ms ({d:.0} ns/edit)\n", .{
        @as(f64, @floatFromInt(edit_ns)) / 1e6,
        @as(f64, @floatFromInt(edit_ns)) / 100_000.0,
    }) catch "";
    try stdout.writeStreamingAll(io, s);

    // 3. Renderer double-buffered diff frame generation (60x200 screen, 1000 frames)
    var rend = try Renderer.init(alloc, 60, 200);
    defer rend.deinit();
    rend.clear(theme_mod.nord.fg, theme_mod.nord.bg);
    _ = try rend.buildFrame(0, 0, .block, true);

    const t4 = std.Io.Clock.awake.now(io);
    for (0..1000) |i| {
        const r: u16 = @intCast(i % 60);
        _ = rend.drawText(r, 6, 80, "const x: u32 = 42; // nord truecolor frame", .{
            .fg = theme_mod.nord.syn_keyword,
            .bg = theme_mod.nord.bg,
        });
        _ = try rend.buildFrame(r, 6, .block, true);
    }
    const t5 = std.Io.Clock.awake.now(io);
    const rend_ns = t4.durationTo(t5).nanoseconds;
    s = std.fmt.bufPrint(&out, "3. Diff Renderer 1,000 frames (200x60): {d:.2} ms ({d:.1} us/frame)\n", .{
        @as(f64, @floatFromInt(rend_ns)) / 1e6,
        @as(f64, @floatFromInt(rend_ns)) / 1e6,
    }) catch "";
    try stdout.writeStreamingAll(io, s);

    // 4. Tree-sitter Zig viewport highlight benchmark
    if (ts.TsRuntime.load()) |rt_val| {
        var rt = rt_val;
        defer rt.deinit();
        var zbuf = try Buffer.initFromSlice(alloc, @embedFile("editor.zig"));
        defer zbuf.deinit();
        var hl = ts.Highlighter.init(alloc, &rt);
        defer hl.deinit();
        hl.setLanguage(io, .zig, null);

        const t6 = std.Io.Clock.awake.now(io);
        hl.update(&zbuf);
        const t7 = std.Io.Clock.awake.now(io);

        var spans: std.ArrayList(ts.HighlightSpan) = .empty;
        defer spans.deinit(alloc);
        const vis_end = zbuf.lineEnd(@min(60, zbuf.lineCount() - 1));
        const t8 = std.Io.Clock.awake.now(io);
        for (0..100) |_| {
            try hl.queryViewport(&zbuf, 0, vis_end, &spans);
        }
        const t9 = std.Io.Clock.awake.now(io);
        s = std.fmt.bufPrint(&out, "4. Tree-sitter Zig parse ({d}B): {d:.2} ms | viewport query (60L): {d:.1} us ({d} spans)\n", .{
            zbuf.len(),
            @as(f64, @floatFromInt(t6.durationTo(t7).nanoseconds)) / 1e6,
            @as(f64, @floatFromInt(t8.durationTo(t9).nanoseconds)) / 1e5,
            spans.items.len,
        }) catch "";
        try stdout.writeStreamingAll(io, s);
    }

    // 5. fff file search benchmark
    var finder = try fff.FffFinder.init(alloc, io, ".");
    defer finder.deinit();
    var resp = fff.SearchResponse{};
    defer resp.deinit(alloc);
    const t10 = std.Io.Clock.awake.now(io);
    for (0..100) |_| {
        try finder.searchFiles("editor", null, 30, &resp);
    }
    const t11 = std.Io.Clock.awake.now(io);
    s = std.fmt.bufPrint(&out, "5. fff file search ({s}, {d} files): {d:.1} us/query ({d} hits)\n", .{
        if (finder.using_fff) "libfff_c.so" else "zig-fallback",
        resp.total_files,
        @as(f64, @floatFromInt(t10.durationTo(t11).nanoseconds)) / 1e5,
        resp.items.items.len,
    }) catch "";
    try stdout.writeStreamingAll(io, s);
}
