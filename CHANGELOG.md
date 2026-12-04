# Changelog

All notable changes to goose-tui are recorded here.

The format is [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the
project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
Before 1.0 the minor version may break the API; a patch release does not.

## [0.2.0] - 2026-12-04

### Added

- **Colour profiles** (`color.goose`, new module). `tui::detect_profile()`
  reads `NO_COLOR`, `COLORTERM` and `TERM` once (through the same popen
  channel as the size read — Goose externs cannot return a pointer, so
  `getenv` is out) and `App.profile` degrades every frame at emit time:
  truecolor → 256 → 16 → mono, deterministic nearest-colour mapping
  (`degrade`), so `TERM=dumb` and `NO_COLOR` get text and attributes instead
  of `38;2` noise. The canvas still holds exact colours; the diff is
  unaffected. Tests: `tests/units.goose` (`colours_profile`). Demo:
  `examples/08_colors.goose`.
- **Kitty keyboard sub-parameters.** The decoder now parses
  `codepoint:shifted:layout` and the `;event:mods` form of `CSI u` and every
  arrow/tilde key: event type 3 (release) produces no event, press/repeat are
  keys, and modifiers ride in sub-parameter 1. The plain forms are unchanged.
  Tests: `tests/decoder.goose` (`kitty_subparams`, 13 cases).
- **Resize keeps the screen.** The run loop blits the front buffer across a
  resize (`front_resize`, Loon's trick): the overlap stays matched and only
  the new ground repaints, so a resize no longer repaints the whole screen.
  Tests: `tests/diff.goose` (`resize_blit`).
- **Write-failure self-heal.** A failed frame write invalidates the front
  buffer (Loon's stage/commit rule), so the next frame is a full redraw and
  memory and screen reconverge instead of drifting apart.

### Changed

- **No C in the package.** The platform layer moved from `src/term.c` (155
  lines) to an `extern "tui_posix" { … }` block in `tui.goose`, bound to the
  system library by name through `tui.build` (Goose v2026.4 dynamic externs).
  `goose run` now needs no C toolchain; `goose build` still uses one, for the
  runtime. The code is formatted with the new `goose format`.
- **Window size is polled via `/bin/stty size`** (a fork, throttled to
  250 ms), not `ioctl(TIOCGWINSZ)`: `ioctl` is variadic, and a variadic libc
  function called through the fixed-arity pointer the extern machinery builds
  fails on Darwin arm64. Resize latency is now bounded by the poll interval
  rather than one frame. Also works under tmux/screen.
- `sync_size(t, now_ms)` takes the current time; `write_out` returns whether
  all bytes were written; `present` takes the colour profile as its last
  argument; `App` gains `profile` (default `PROFILE_TRUECOLOR`).

### Removed

- **Signal- and panic-time restore.** Goose function values cannot be stored,
  so `signal()`/`atexit()` cannot be given a Goose callback. The terminal is
  restored on every normal path through `close()`; a process killed by a
  signal leaves the terminal in raw mode (the same trade-off Loon makes).

### Added

- A release workflow: a `v*` tag builds the demo programs with
  `goose build --standalone` on macOS and Linux, smoke-tests them, and attaches
  the archives and their SHA-256 sums to the GitHub release. Release notes come
  from this file.

## [0.1.0] - 2026-10-28

First release. The API is expected to move before 1.0.

### Added

- Terminal lifecycle: raw mode, alternate screen, hidden cursor, autowrap
  off, mouse opt-in, restore on exit, signals and panic. Six `extern fn`s over
  `src/term.c`; everything above them is Goose.
- A cell canvas with a damage-diff presenter: an idle frame writes 0 bytes,
  and an unchanged caret is not redrawn.
- Wide glyphs (`中` claims two cells, the tail is a marker, overwriting either
  half repairs both) and combining marks.
- An event decoder for CSI/SS3 keys, modifiers, `CSI u`, SGR mouse, bracketed
  paste (chunked) and resize, with a lone `ESC` resolved by a 25 ms timeout.
- Immediate-mode widgets: `panel`, `para`, `ellipsis`, `list`, `table`,
  `tabs`, `input`, `gauge`, `spark`, `scrollbar`, `log_view`, `status`,
  `help`, `focus`, plus the drawing primitives they are built from.
- Rectangle arithmetic: `split_h`, `split_v`, `split_w`, `inset`, `centre`,
  rows and columns.
- Four themes (`dark`, `light`, `mono`, `nord`) as flat structs.
- Headless testing: `tui::screen_text`, `tui::present` and `tui::headless`.
- Seven runnable examples, each with `--dump`, `--keys` and `--frames`.
- Four Goose test suites (260 assertions) and a pty test (17 checks).

### Known limits

- POSIX only: macOS and Linux. A Windows backend does not exist; see
  [`docs/platforms.md`](docs/platforms.md).
- No terminfo and no capability probing; the ANSI/xterm subset is emitted
  unconditionally, with colours degrading in the terminal.
- Bracketed paste is decoded but not enabled by the framework.
