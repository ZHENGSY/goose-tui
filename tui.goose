// tui/tui.goose -- the terminal, the application object, and the run loop.
//
// This is the package entry point: `import tui from "…"` reaches the names in
// every module of the package, because they all declare `namespace tui`.
//
//   var t = tui::term();
//   if !tui::open(t) { return; }
//   var app = tui::app();
//   var c = tui::canvas(t.w, t.h);
//   tui::run(app, t, c) { cv, ev => … };
//   tui::close(t);
//
// Functions are called with the namespace, never as methods: uniform call
// syntax does not cross a namespace, so `t.open()` does not resolve here.

namespace tui;

import std;
import os;      // clock_ns(); the only thing taken from it
import cell;
import color;
import rect;
import keys;
import theme;
import widgets;
import utf8;

// --- the POSIX boundary -------------------------------------------------------
//
// Since Goose v2026.4 there is no C here at all: the six platform calls used to
// live in src/term.c, and are now an `extern "tui_posix"` block bound to the
// system library by name (spec §7.10), mapped in tui.build with
//
//   dylibs_macos = ["tui_posix=libSystem.B.dylib"];
//   dylibs_linux = ["tui_posix=libc.so.6"];
//
// `goose run` needs no C toolchain; `goose build` still uses one for the
// runtime. What the old C gave that Goose cannot express is a signal handler
// (function values cannot be stored, so `signal()` cannot be called): the
// terminal is restored on every normal path through close(), but a process
// killed by a signal now leaves the terminal in raw mode, as Loon does.

struct Size { rows: i32, cols: i32 }

// termios is opaque: the same buffer goes to tcgetattr and tcsetattr, and
// 192 bytes covers the 64-bit Linux and Darwin structs without assuming
// their fields (the trick Loon uses).
struct Termios { words: u64[24] }

// Matches C `struct pollfd`; Goose structs are packed, and these fields are
// naturally aligned anyway.
struct PollFd { fd: i32, events: i16, revents: i16 }

extern "tui_posix" {
    fn isatty(fd: i32) -> i32;
    fn tcgetattr(fd: i32, t: Termios&) -> i32;
    fn tcsetattr(fd: i32, action: i32, t: const Termios&) -> i32;
    fn cfmakeraw(t: Termios&);
    fn c_poll(fds: PollFd&, count: u64, timeout: i32) -> i32 = "poll";
    fn c_read(fd: i32, buf: u8&, count: u64) -> i64 = "read";
    fn c_write(fd: i32, buf: const u8&, count: u64) -> i64 = "write";
    fn popen(command: const u8&, mode: const u8&) -> u64;
    fn pclose(stream: u64) -> i32;
    fn fgets(buffer: u8&, limit: i32, stream: u64) -> u64;
}

let POLLIN:  i16 = 1;
let TCSANOW: i32 = 0;

// How often the run loop re-reads the terminal size, in ms. There is no
// SIGWINCH and no ioctl: `ioctl` is variadic, and a variadic function called
// through the fixed-arity function pointer the extern machinery builds fails
// on Darwin arm64 (verified: the direct call works, the pointer call returns
// ENOTTY). So the size comes from `/bin/stty size` like Loon's, which reads
// the kernel tty size and works under tmux and screen too, at a fork per
// poll. 250 ms keeps a resize under a third of a second.
let SIZE_POLL_MS: i64 = 250;

// --- terminal ---------------------------------------------------------------

struct Term {
    on:      bool,
    w:       i32,
    h:       i32,
    idle_ms: i32,       // how long a frame waits for input before ticking
    sized:   bool,
    saved:   Termios,   // the termios tcgetattr returned on open
    raw:     bool,      // whether tcsetattr(raw) succeeded and is undone by close
    errs:    i32,       // consecutive poll/read failures; Goose sees no errno,
    // so a short burst of transient errors rides through
    // and a sustained one ends the loop cleanly
    checked_ms: i64,    // when the size was last polled
}

fn term() -> Term {
    return Term { on: false, w: 80, h: 24, idle_ms: 50, sized: false,
                  saved: Termios { [0; 24] }, raw: false, errs: 0, checked_ms: 0 };
}

// write(2) until the slice is gone. False on a write error: the caller treats
// that as "the terminal may have missed bytes" and redraws fully.
fn detail_write_all(s: const u8[:]) -> bool {
    var at: i64 = 0;
    while at < s.len {
        let n = c_write(1, s[at], (s.len - at) as u64);
        if n <= 0 { return false; }
        at += n;
    }
    return true;
}

// stty reads the kernel's current tty size on Linux and macOS, including
// PTYs owned by tmux or screen, without an ioctl (which dynamic externs
// cannot call: see the note on SIZE_POLL_MS).
fn detail_winsize(out: Size&) -> bool {
    let command = if file_exists("/bin/stty") { "/bin/stty size 2>/dev/null\0" }
                  else { "/usr/bin/stty size 2>/dev/null\0" };
    let mode = "r\0";
    let stream = popen(command[0], mode[0]);
    if stream == 0 { return false; }
    var bytes: u8[64] = [0; 64];
    let filled = fgets(bytes[0], 64, stream) != 0;
    if pclose(stream) != 0 || !filled { return false; }
    let end = find(bytes[..], "\n");
    let gap = find(bytes[..], " ");
    if gap < 1 || end <= gap + 1 { return false; }
    let rows, rows_ok = parse_int(bytes[..gap]);
    let cols, cols_ok = parse_int(bytes[gap + 1..end]);
    if !rows_ok || !cols_ok || rows <= 0 || cols <= 0 { return false; }
    out.rows = rows as i32;
    out.cols = cols as i32;
    return true;
}

// One non-blocking read. 0 = the timeout passed, >0 = bytes, <0 = end of input.
// A transient poll or read failure (EINTR and friends, which Goose cannot
// name) counts toward t.errs; a sustained failure ends the loop the way the
// old EIO path did.
fn detail_read(t: Term&, buf: u8[:], ms: i32) -> i32 {
    if buf.len <= 0 { return 0; }
    var p = PollFd { fd: 0, events: POLLIN, revents: 0 };
    let r = c_poll(p, 1, if ms < 0 { 0 } else { ms });
    if r == 0 { return 0; }
    if r < 0 {
        t.errs += 1;
        if t.errs > 64 { return -1; }
        return 0;
    }
    let n = c_read(0, buf[0], buf.len as u64);
    if n > 0 { t.errs = 0; return n as i32; }
    if n == 0 { return -1; }                    // end of input
    t.errs += 1;
    if t.errs > 64 { return -1; }
    return 0;
}

// Enters raw mode and the alternate screen. False when stdin or stdout is not
// a terminal: the caller decides whether to fall back or to draw to a file
// with tui::screen_text instead.
fn open(t: Term&) -> bool {
    if t.on { return true; }
    if isatty(0) != 1 || isatty(1) != 1 { return false; }
    if tcgetattr(0, t.saved) != 0 { return false; }
    var raw = t.saved;
    cfmakeraw(raw);               // no echo, no line discipline, no ISIG
    if tcsetattr(0, TCSANOW, raw) != 0 { return false; }
    t.raw = true;
    // Everything printed through std::print reaches the terminal before the
    // first escape sequence does.
    flush_stdout();
    var begin: u8[>..] = [];
    begin.append("\x1b[?1049h\x1b[?25l\x1b[?7l\x1b[0m\x1b[2J\x1b[H");
    //   ?1049h alternate screen; ?25l hide the cursor; ?7l no autowrap (the
    //   last column is ours); 0m 2J [H reset, clear, home.
    if !detail_write_all(begin[..]) {
        detail_restore(t);
        return false;
    }
    t.on = true;
    t.errs = 0;
    sync_size(t, clock_ms());
    return true;
}

// Leaves the terminal exactly as open() found it.
fn detail_restore(t: Term&) {
    var end: u8[>..] = [];
    end.append("\x1b[0m\x1b[?1000l\x1b[?1002l\x1b[?1006l\x1b[?7h\x1b[?25h\x1b[?1049l");
    detail_write_all(end[..]);
    if t.raw {
        tcsetattr(0, TCSANOW, t.saved);
        t.raw = false;
    }
}

fn close(t: Term&) {
    if !t.on { return; }
    detail_restore(t);
    t.on = false;
}

// Mouse reporting is off by default so the terminal's own text selection
// keeps working. Turn it on to receive Event.Mouse.
fn set_mouse(t: Term&, on: bool) {
    var s: u8[>..] = [];
    s.append(if on { "\x1b[?1000h\x1b[?1002h\x1b[?1006h" }
             else { "\x1b[?1000l\x1b[?1002l\x1b[?1006l" });
    detail_write_all(s[..]);
}

// Re-reads the window size (a stty fork). Returns true when it changed (or
// on the first call), which is the resize signal the run loop delivers as
// Event.Resize. On a stty failure the last known size stands. The run loop
// throttles this to SIZE_POLL_MS; callers outside the loop pay a fork per
// call and should throttle too.
fn sync_size(t: Term&, now_ms: i64) -> bool {
    if t.on && now_ms - t.checked_ms < SIZE_POLL_MS && t.sized { return false; }
    t.checked_ms = now_ms;
    var s = Size { rows: 0, cols: 0 };
    if !detail_winsize(s) { return false; }
    if s.cols <= 0 || s.rows <= 0 { return false; }
    let changed = !t.sized || s.cols != t.w || s.rows != t.h;
    t.w = s.cols;
    t.h = s.rows;
    t.sized = true;
    return changed;
}

// One non-blocking read. 0 = the timeout passed, >0 = bytes, <0 = end of input.
fn poll(t: Term&, buf: u8[:]) -> i32 { return detail_read(t, buf, t.idle_ms); }

fn write_out(t: Term&, s: const u8[:]) -> bool {
    if !t.on { return false; }
    return detail_write_all(s);
}

fn clock_ms() -> i64 { return clock_ns() / 1000000; }

// --- application ------------------------------------------------------------

struct App {
    running:        bool,
    theme:          Theme,
    quit_on_ctrl_c: bool,
    cursor:         Cursor,
    now_ms:         i64,
    frames:         i64, // frames drawn since the loop started
    profile:        u8,  // what the terminal can show (color.goose); colours
    // degrade at emit time. Defaults to truecolor; set
    // it with `a.profile = tui::detect_profile();`
}

fn app() -> App {
    return App {
        running:        true,
        theme:          theme_dark(),
        quit_on_ctrl_c: true,
        cursor:         cursor_hidden(),
        now_ms:         0,
        frames:         0,
        profile:        PROFILE_TRUECOLOR,
    };
}

fn quit(a: App&) { a.running = false; }

// Where the hardware cursor goes this frame. Widgets that own a caret return
// a Cursor; pass it on, or leave the cursor hidden.
fn set_cursor(a: App&, cur: Cursor) { a.cursor = cur; }
fn hide_cursor(a: App&) { a.cursor = cursor_hidden(); }

// --- the run loop -----------------------------------------------------------
//
// One frame:
//
//   1. notice a resize, resize the canvas and deliver Event.Resize;
//   2. read whatever input is waiting and deliver one event per event;
//   3. if nothing happened, deliver Event.None so animations can tick;
//   4. diff the canvas against what the terminal shows and write the delta.
//
// The block is called at least once per frame and draws; it may be called
// several times in one frame (once per event), in which case only the last
// call's drawing is presented. Drawing is cheap; presenting is the diff.
//
// `Event.None` is the frame where nothing happened: that is where you advance
// a spinner, using `app.now_ms`.

// Every frame starts from the theme's background, with the cursor hidden: a
// draw block never has to erase what the last frame left behind, and a widget
// that owns a caret asks for it explicitly.
fn begin_frame(a: App&, c: Canvas&) {
    canvas_clear(c, style(a.theme.fg, a.theme.bg));
    a.cursor = cursor_hidden();
}

fn run<F>(a: App&, t: Term&, c: Canvas&) {
    var front: Cell[>..]  = [];
    var out:   u8[>..]    = [];
    var buf:   u8[..1024] = [0; 1024];
    var dec = decoder();
    var shown = cursor_hidden();

    invalidate(front);
    while a.running {
        a.now_ms = clock_ms();
        a.frames += 1;

        // 1. geometry
        if sync_size(t, a.now_ms) {
            if t.w != c.w || t.h != c.h {
                let old_w = c.w;
                let old_h = c.h;
                canvas_resize(c, t.w, t.h);
                // Keep what the terminal shows over the overlap instead of
                // repainting the whole screen: front_resize copies the old
                // front buffer into the new shape (Loon's blit), so a resize
                // emits only the new ground and the screen does not flash.
                front_resize(front, old_w, old_h, t.w, t.h);
            }
            begin_frame(a, c);
            F(c, Event.Resize { w: t.w, h: t.h });
        }

        // 2. input: every event waiting, in order
        var got: i32 = 0;
        let n = poll(t, buf[..]);
        if n < 0 {
            // end of input (the terminal went away): leave the loop cleanly
            a.running = false;
            break;
        }
        if n > 0 {
            let now = a.now_ms;
            feed(dec, buf[..(n as i64)], now) { ev =>
                got += 1;
                if a.quit_on_ctrl_c && is_ctrl_c(ev) { a.running = false; }
                begin_frame(a, c);
                F(c, ev);
            };
        }
        flush(dec, a.now_ms) { ev =>
            got += 1;
            begin_frame(a, c);
            F(c, ev);
        };

        // 3. nothing happened: a frame to animate in
        if got == 0 {
            begin_frame(a, c);
            F(c, Event.None);
        }

        // 4. present
        present(out, c, front, a.cursor, shown, a.profile);
        if out.len > 0 {
            if !write_out(t, out) {
                // A write failed mid-frame: the terminal may have missed
                // bytes, so memory and screen can no longer agree (Loon's
                // stage/commit rule). Invalidate the front buffer and let
                // the next frame redraw everything.
                invalidate(front);
            }
        }
    }
}

// --- headless ---------------------------------------------------------------
//
// The same draw block, the same decoder, no terminal: `input` is fed as if it
// had been typed, then `ticks` idle frames are delivered (with the clock
// advancing 16 ms per tick, so animations move), and the canvas holds what the
// last frame drew. This is how the tests check behaviour without a pty:
//
//   tui::headless(app, c, "jj\r", 3) { cv, ev => frame(cv, ev) };
//   print(tui::screen_text(c));
//
// Nothing is written anywhere and nothing is measured, so a test is a golden
// comparison of `screen_text`.
fn headless<F>(a: App&, c: Canvas&, input: const u8[:], ticks: i32) {
    var dec = decoder();
    a.now_ms = 0;
    a.frames += 1;
    begin_frame(a, c);
    F(c, Event.None);
    feed(dec, input, a.now_ms) { ev =>
        a.frames += 1;
        begin_frame(a, c);
        F(c, ev);
    };
    flush(dec, a.now_ms) { ev =>
        a.frames += 1;
        begin_frame(a, c);
        F(c, ev);
    };
    var i: i32 = 0;
    while i < ticks && a.running {
        a.now_ms += 16;
        a.frames += 1;
        begin_frame(a, c);
        F(c, Event.None);
        i += 1;
    }
}
