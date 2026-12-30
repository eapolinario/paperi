# Paperi

> What you write should outlive your editor.

Paperi is a single-file text editor for Linux, built from first principles in
Zig. Open one existing UTF-8 file, edit its contents, and save to the same
path. No workspace, file tree, or format conversion.

**Status: headless prototype.** The editing engine works without a display
or a parser. The current executable is a small command driver for trying it
out. The desktop view, optional CommonMark preview, and Org-mode support are
still ahead. A Markdown file is plain text for now.

## Try it

From a checkout on Linux with Nix flakes enabled, create a scratch file:

```sh
note=$(mktemp)
printf '*xe paperi* — minha cartinha\n' > "$note"
nix run . -- "$note"
```

Enter these commands one per line:

```text
find cartinha
insert carta
undo
redo
print
save
quit
```

`find` selects the next literal match, wrapping once. `insert` replaces
the selection or inserts at the caret. The prompt shows the selection's
UTF-8 byte offsets; a leading `*` means unsaved edits. Use `left`, `right`,
`backspace`, and `delete` to move or delete by grapheme cluster. `newline`
uses the surrounding line ending. Type `help` for the full list.

Only `save` writes to disk. Use `discard` to abandon unsaved changes.
Piped commands stop on the first error; EOF with unsaved edits exits
unsuccessfully without an implicit save.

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
just run --help
just fmt
just lint
```

Without Nix, install Zig **0.17.x**, pkg-config, and the development files
for [utf8proc](https://github.com/JuliaStrings/utf8proc). Run `zig build` and
`zig build test`. The binary is `zig-out/bin/paperi`.

The flake targets `x86_64-linux` and `aarch64-linux`. `nix build` produces
`result/bin/paperi`. `nix flake check` builds the native package, runs the
Zig tests, and exercises an edit/save round trip with the installed binary.

## Design

- [Buffer](src/Buffer.zig) owns a growable, contiguous UTF-8 byte array and
  line-start offsets. Rebuilding this index on each edit is deliberate for
  the first version. Benchmark large files before considering a rope.
- [Editor](src/Editor.zig) handles selections, search, and reversible edits.
  [Grapheme navigation](src/grapheme.zig) uses utf8proc through Zig bindings.
- [Session](src/Session.zig) binds the editor to a single
  [file](src/DocumentFile.zig). The command driver is separate from editing
  and persistence.

The next step is a custom desktop editing surface with library-backed text
shaping and drawing. Markdown will target [CommonMark](https://spec.commonmark.org/0.31.2/)
without GitHub extensions. Org-mode follows as a separate format.

## The name

On 17 October 1645, during the *Insurreição Pernambucana*, Potiguara
captain Diogo da Costa wrote in Old Tupi to his younger brother Pedro Poti.
He called what he was sending *xe paperi* — *minha cartinha*, “my little
letter.” See [the manuscript and annotated translation](https://www.scielo.br/j/bgoeldi/a/vy7RnrNvd5B4rrCCX6vVx4d/?lang=pt#f04)
and Eduardo Navarro's [note on the diminutive](https://www.scielo.br/j/bgoeldi/a/vy7RnrNvd5B4rrCCX6vVx4d/?lang=pt#fn157).
