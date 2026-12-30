# Paperi

> What you write should outlive your editor.

Paperi is a single-file Markdown reader and editor for Linux, written in Zig.
Open one existing UTF-8 file in **View**. Read it in a centered column on black.
Choose **Edit** to work on the original Markdown in the same window.

## Try it

On a Linux desktop with Nix flakes enabled, try a scratch file from a checkout:

```sh
note=$(mktemp)
printf '# Carta\n\n*xe paperi* — minha cartinha\n' > "$note"
nix run . -- "$note"
```

With the installed binary, run `paperi FILE` or `paperi -- -name.md` for a
filename starting with `-`. The desktop replaces the prototype command driver.
Paperi no longer reads commands from stdin.

| Action | Shortcut |
| --- | --- |
| Switch between View and Edit | `Ctrl+E` |
| Scroll in View | Arrow keys, `Space`, `Shift+Space`, `Page Up` / `Page Down` |
| Move and select in Edit | Arrows, `Home` / `End`, hold `Shift` to extend, or drag |
| Select all, copy, cut, paste in Edit | `Ctrl+A`, `Ctrl+C`, `Ctrl+X`, `Ctrl+V` |
| Undo or redo in Edit | `Ctrl+Z`, `Ctrl+Shift+Z` or `Ctrl+Y` |
| Save to the original file | `Ctrl+S` |
| Close | `Ctrl+W` or `Ctrl+Q` |

Switching to View renders your current edits without saving. A leading `*` in
the title means you have unsaved changes. Closing then offers **Save**,
**Discard**, or **Cancel**. If saving fails, your edits stay open.

This prototype requires a regular file, not a symlink or a hard-linked file.
It checks for external changes and saves by atomic replacement in the same
directory. It preserves permission bits, but not all metadata such as extended
attributes. There is no autosave or crash recovery. Use scratch files while
testing.

## Development

```sh
nix develop          # or: direnv allow
zig version          # 0.17.1 with the current lockfile
just                 # list recipes
just build
just test
zig build test --seed=1845  # replay the Nix check's generated cases
just run "my notes.md"     # open an existing file
just run --help
just fmt
just lint
```

Without Nix, install Zig **0.17.x**, pkg-config, and development files for
GTK 4.12 or newer, Pango/Cairo, [cmark-gfm](https://github.com/github/cmark-gfm)
(core and extensions) and [utf8proc](https://github.com/JuliaStrings/utf8proc).
Run `zig build` and `zig build test`. The binary is `zig-out/bin/paperi`.

The flake targets `x86_64-linux` and `aarch64-linux`. `nix build` produces
`result/bin/paperi`. `nix flake check` also drives the installed GTK window
through a read/edit/save round trip on an isolated Xvfb display.

## Testing

Prefer properties over isolated examples. `just test` runs without a display
and explores a fresh seed each time. Nix uses a fixed seed for repeatable CI.
The [deterministic simulation](src/controller_simulation.zig) drives the real
controller and editor against an in-memory file. It checks text, selection,
history, dirty state and disk contents against an independent snapshot model
after each generated action, including external changes and failed saves.
Real filesystem tests cover atomic replacement separately.

On failure, use the printed `zig build test --seed=N` command with the same
checkout and toolchain. Each generated case has its own random stream. A
simulation failure also prints the event sequence up to the failing step.
Reduce that sequence to a regression test before fixing the bug.

## Design

- [Buffer](src/Buffer.zig) owns a growable, contiguous UTF-8 byte array and
  line-start offsets. Rebuilding this index on each edit is deliberate for
  the first version. Benchmark large files before considering a rope.
- [Editor](src/Editor.zig) handles selections, search, and reversible edits.
  [Grapheme navigation](src/grapheme.zig) uses utf8proc through Zig bindings.
- [Session](src/Session.zig) binds the editor to a single
  [file](src/DocumentFile.zig). [Controller](src/Controller.zig) owns mode,
  editing and close decisions independently of GTK.
- [Desktop](src/Desktop.zig) connects GTK input to the controller and switches
  between [Reader](src/Reader.zig) and [Source](src/Source.zig). Both use
  Pango and Cairo for text layout and drawing. Wrapping never inserts line
  breaks into the file.

View uses [CommonMark](https://spec.commonmark.org/) with
[pipe tables](https://github.github.com/gfm/#tables-extension-) as its only
GitHub extension. Cells wrap as you resize the window and respect column
alignment. Links and HTML are inert. Images are represented by their descriptions,
without fetching resources. Saving always writes the editor's UTF-8 bytes
directly, preserving untouched line endings and Markdown syntax.

## The name

On 17 October 1645, during the *Insurreição Pernambucana*, Potiguara
captain Diogo da Costa wrote in Old Tupi to his younger brother Pedro Poti.
He called what he was sending *xe paperi* — *minha cartinha*, “my little
letter.” See [the manuscript and annotated translation](https://www.scielo.br/j/bgoeldi/a/vy7RnrNvd5B4rrCCX6vVx4d/?lang=pt#f04)
and Eduardo Navarro's [note on the diminutive](https://www.scielo.br/j/bgoeldi/a/vy7RnrNvd5B4rrCCX6vVx4d/?lang=pt#fn157).
