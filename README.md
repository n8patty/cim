# cim

A blazing-fast modal terminal text editor written in **Zig 0.16**, built exclusively for terminals powered by **libghostty** (such as Ghostty). No plugin system — fast, self-contained, native performance out of the box.

## Architecture & Speed

- **Gap Buffer + O(1) Gap Line-Offset Table (`src/buffer.zig`)**: Typing and inserting newlines at the cursor updates zero trailing line offsets. Bulk file loading uses `@Vector(32, u8)` SIMD newline indexing (~1.4 GB/s) and feeds Tree-sitter directly via zero-copy slices.
- **Zero-Alloc Double-Buffered Diff Renderer (`src/renderer.zig`)**: Diffs compact 16-byte screen cells with SGR attribute-delta emission and flushes each frame in a single `write()` syscall wrapped in libghostty's Synchronized Output (`DEC 2026`) at ~54 µs/frame.
- **libghostty-Only Terminal Engine (`src/terminal.zig`, `src/kitty_gfx.zig`)**: Verifies a libghostty terminal at startup (environment + live `XTVERSION` probe) and unconditionally uses Kitty Keyboard Protocol (`CSI > 5 u`), **Kitty Graphics Protocol** (`APC G ... ST` native GPU image viewing & inline Markdown/code image previews), Synchronized Output (`?2026h`), Grapheme Cluster Mode (`?2027h`), 24-bit Truecolor, styled RGB undercurls (`4:3` + `58;2;r;g;b`), SGR mouse, Bracketed Paste, and OSC 52 clipboard.
- **Tree-sitter (`src/treesitter.zig`)**: Uses `libtree-sitter.so` with compiled-in `tree-sitter-zig` and `tree-sitter-go` grammars (`vendor/tree-sitter-zig`, `vendor/tree-sitter-go`) plus automatic dynamic discovery of `.so` grammars (e.g. `/usr/lib64/nvim/parser/*.so`, `~/.local/share/cim/parsers/*.so`). Performs incremental `ts_tree_edit` re-parses and queries **only visible viewport bytes**.
- **Go Development, Format-on-Save & Auto-Organize Imports (`src/format.zig`, `src/lsp.zig`)**: Full Go support with native Tree-sitter highlighting, `gopls` LSP (`go.mod`/`go.work` root discovery, `source.organizeImports`, `textDocument/formatting`, diagnostics, `gd`, `gr`, `K`, completion), automatic tab indentation in `.go` files, format-on-save (`gopls` → `gofmt -s` / `zig fmt` / `rustfmt` / `clang-format`), and auto-organizing imports (`gopls` → `goimports` → built-in native Go import organizer that adds missing stdlib imports, drops unused imports, and sorts/groups stdlib vs third-party packages). Plus `:gotest`, `:govet`, and `:gobuild` wired into the Vim Quickfix List.
- **Emacs-Style Minibuffer backed by `fff` (`src/fff.zig`, `src/minibuffer.zig`)**: Loads `libfff_c.so` (`dmtrKovalenko/fff` v0.11.0) directly via C FFI for sub-millisecond fuzzy file picking (`fff_search`), frecency tracking (`fff_track_query`), `file:line:col` jumping, and SIMD content grep (`fff_live_grep`).
- **Vim Motions & Minibuffer Quickfix (`src/vim.zig`, `src/quickfix.zig`)**: Normal, Insert, Visual (`v`/`V`), Replace (`R`), counts, motions, operators (`d/c/y/>/</gu/gU`), text objects (`iw/aw/i(/a(/i[/a[/i{/a{/i"/a"/ip/ap/if/af`), undo/redo groups, dot-repeat (`.`), marks, jump list (`C-o`/`C-i`), and Quickfix list browsing/fuzzy-filtering right inside the minibuffer (`Space q` / `:copen`, `]q`/`:cn`, `[q`/`:cp`, `:grep`, `:make`, `:qflsp`, `C-q` from fff/grep).
- **Async LSP Client (`src/lsp.zig`)**: Single-threaded non-blocking JSON-RPC 2.0 over stdio polled inside the main event loop (`zls`, `clangd`, `rust-analyzer`, `lua-language-server`, `gopls`, `pyright`, `typescript-language-server`) with diagnostics (curly RGB undercurls + gutter signs + virtual text), `gd`, `gr` (into Quickfix), `K` (hover), and `C-n` insert completion.
- **`.mt` Plain-Text Notes (`src/mt.zig`)**: Native support for `.mt` plain-text files with YAML frontmatter (`id`, `title`, `aliases`, `tags`), `[[link#section|alias]]` backlinks across files (with live `←N` backlink counter in statusline), `![[image.png|width]]` image links rendered via the Kitty Graphics Protocol, syntax highlighting for frontmatter/image links/backlinks/`#tags` (keeping the body plain text with no markdown preview), insert-mode `[[` & `#` completion (`C-n`), daily notes, note extraction, and backlink-updating renames.
- **Themes (`src/theme.zig`)**: 24-bit truecolor themes with **Nord** as default, plus `nord-light`, `tokyo-night`, `catppuccin-mocha`, `gruvbox-dark`, and `kanagawa` (switchable live via `:theme <name>` or `M-x theme`).

## Build & Run

```bash
# Optimized release build
zig build -Doptimize=ReleaseFast

# Run unit tests
zig build test

# Run microbenchmarks
./zig-out/bin/cim --bench

# Launch in Ghostty / a libghostty terminal
./zig-out/bin/cim src/main.zig
./zig-out/bin/cim --theme nord src/buffer.zig:42
```

## Keybindings

| Feature | Keybindings / Commands |
|---|---|
| **Emacs Minibuffer (fff)** | `C-x C-f` / `Space f` (fff file picker), `C-x g` / `Space g` (fff live grep), `C-x b` / `Space b` (buffers), `M-x` (command palette), `Space t` (theme picker) |
| **Minibuffer Editing** | `C-a`, `C-e`, `C-f`, `C-b`, `M-f`, `M-b`, `C-k`, `C-u`, `C-w`, `C-n`/`C-p`, `C-q` (send to Quickfix), `C-g`/`Esc` (abort) |
| **Quickfix (Minibuffer)** | `Space q` / `:copen` (fuzzy-filter quickfix in minibuffer, `M-d` drop entry), `:cclose` (clear), `]q` / `:cn`, `[q` / `:cp`, `:cfirst`, `:clast`, `:cc N`, `:grep <pat>`, `:make [cmd]`, `:qflsp`, `C-q` in `find-file`/`live-grep` |
| **Multicursor (Neovim 0.13)** | `Q` (toggle cursor), `1Q` / `[N]Q` (spawn on all / next N search matches), `{Visual}Q` (cursor per line + follow ON), `Ctrl-LeftMouse` (toggle cursor), `q=` / `1q=` / `2q=` (toggle/set follow mode), `C-l` (clear & save), `gQ` (restore), `g<C-a>` / `g<C-x>` (sequential inc/dec) |
| **Grapple (File Tagging)** | `Space m` / `M-m` / `:gtag` (toggle grapple on current file), `Space M` / `Space e` / `M-e` / `:grapple` (view/filter/manage grappled files in minibuffer: `M-d` untag, `M-j`/`M-k` reorder), `M-h/j/k/l/y/u/i/o` or `Space h/j/k/l/y/u/i/o` (direct non-numeric slot hop), `]t` / `[t` or `M-n` / `M-p` (cycle next/prev) |
| **Git & Merge Conflicts** | `Space Gs` / `:Git` (Git status minibuffer: `M-s`/`C-s` stage/unstage, `M-c` commit, `M-r` discard, `C-q` quickfix), `Space Gc` / `:Gcommit`, `Space Gb` / `:Gbranch`, `Space Gl` / `:Glog`, `Space GB` / `:Gblame`, `Space Ga` / `Space Gu` (stage/unstage file), `Space Gr` (reset hunk), `]h`/`[h` (next/prev hunk), `]x`/`[x` (next/prev conflict), `Space co`/`ct`/`cb`/`ca`/`c0` (resolve ours/theirs/both/base/none), `Space cc` / `:Gconflict` (interactive conflict minibuffer) |
| **Function Editing & Oil** | `daf`, `cif`, `yaf`, `vif`, `]f`, `[f` (Tree-sitter function objects/motions); `-`, `Enter`, `g.`, `:oil`, `:w` (editable directory browser) |
| **Vim Surround** | `cs{old}{new}` (change surround, e.g. `cs(<`, `cs"'`, `cst"`), `ds{old}` (delete surround, e.g. `ds(`, `ds"`, `dst`), `ys{motion/obj}{new}` & `yss{new}` (add surround, e.g. `ysiw"`, `ysw<`), `{Visual}S{new}` (surround selection); `cs`/`ds` also work across multicursors |
| **Images (Kitty Graphics)** | Open `.png`/`.jpg`/`.webp`/`.gif`/`.bmp`/`.svg` directly (via CLI, `C-x C-f`, `:e`, or `oil://`), `+`/`=` zoom in, `_` zoom out, `0` reset fit, `-` parent dir; press `K` on any image path (e.g. `![[img.png\|400]]` or `![alt](img.png)`) or `:img [path]` / `M-x preview-image` for inline popup preview |
| **`.mt` Notes** | `Enter` / `gf` (open `![[image]]` via Kitty Graphics, follow `[[link#section]]` or create missing `.mt` file, filter `#tag`), `C-n` in Insert (`[[` note & `#` tag completion), `Space nn` / `:MtNotes`, `Space nb` / `:MtBacklinks` (`C-q` quickfix), `Space nl` / `:MtLinks`, `Space nt` / `:MtTags` (`C-q` quickfix), `Space ns` / `:MtSearch`, `Space nd` / `:MtToday` (`:MtYesterday`, `:MtTomorrow`, `:MtDailies`), `Space nN` / `:MtNew [title]`, `:MtFrontmatter`, `:MtLink`, `:MtLinkNew`, `:MtExtract <title>`, `:MtRename <new-name>` (or `:mt <subcmd>`) |
| **Go & Formatting** | Format & organize imports automatically on `:w` / `C-x C-s` (toggle: `:set [no]formatonsave`), manual `:fmt` / `:imports`, `:gotest`, `:govet`, `:gobuild`, `:make` |
| **LSP** | `gd` (definition), `gr` (references -> Quickfix), `K` (hover), `]d` / `[d` (next/prev diagnostic), `C-n` in Insert (completion) |
| **Themes** | `:theme nord`, `:theme tokyo-night`, `:theme catppuccin-mocha`, `:theme gruvbox-dark`, `:theme kanagawa`, `:theme nord-light`, or `M-x theme` |
| **Options** | `:set rnu` / `:set relativenumber` / `:set nornu` / `:set rnu!` / `M-x toggle-relative-numbers` / `--rnu` (hybrid relative line numbers), `:set [no]formatonsave` |
| **System Clipboard** | `"+y` (OSC 52 copy) |

## License

cim is released under the [MIT License](LICENSE). Code under `vendor/` belongs to its respective authors and keeps its own license:

| Directory | Project | License |
|---|---|---|
| `vendor/tree-sitter` | [tree-sitter](https://github.com/tree-sitter/tree-sitter) | [MIT](vendor/tree-sitter/LICENSE) |
| `vendor/tree-sitter-go` | [tree-sitter-go](https://github.com/tree-sitter/tree-sitter-go) | [MIT](vendor/tree-sitter-go/LICENSE) |
| `vendor/tree-sitter-zig` | [tree-sitter-zig](https://github.com/tree-sitter-grammars/tree-sitter-zig) | [MIT](vendor/tree-sitter-zig/LICENSE) |
| `vendor/fff` | [fff](https://github.com/dmtrKovalenko/fff) | [MIT](vendor/fff/LICENSE) |
