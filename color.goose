// tui/color.goose -- colour profiles: what the terminal can show.
//
// Until now every frame was written as if the terminal understood 24-bit SGR,
// and degradation was the emulator's problem. It is not: `TERM=dumb`, a
// 16-colour console, or `NO_COLOR` all call for different escapes, and a
// framework that never looks loses glyphs or floods a dumb terminal with
// noise (Loon probes the same way, at open time).
//
//   var a = tui::app();
//   a.profile = tui::detect_profile();   // once, after startup
//
// The profile degrades colours at emit time, inside present(): a Canvas keeps
// the exact colours the app asked for, and what leaves the door is what the
// terminal can show. Two frames that agree on a cell also agree on its
// degraded form, so the diff is unaffected.
//
// Detection forks once (`sh -c 'printf ...'`): Goose externs cannot return a
// pointer, so `getenv` is out; the same popen channel that reads the terminal
// size reads the environment. It runs when the caller asks, never per frame.

namespace tui;

import std;

// Ordered so that `a >= b` means "a can show at least what b can".
let PROFILE_MONO:      u8 = 0;  // no colour at all; attributes still work
let PROFILE_16:        u8 = 1;  // the 8/16 ANSI indices
let PROFILE_256:       u8 = 2;  // xterm's 256-colour palette
let PROFILE_TRUECOLOR: u8 = 3;  // 24-bit SGR, nothing to degrade

// --- detection ---------------------------------------------------------------

// The answer from three environment values, as a pure function so a test can
// pin it without an environment. NO_COLOR wins (any non-empty value), then
// COLORTERM's truecolor claim, then what TERM says, then the safe default.
fn profile_from_env(no_color: const u8[:], colorterm: const u8[:], term: const u8[:]) -> u8 {
    if no_color.len > 0 { return PROFILE_MONO; }
    if find(colorterm, "truecolor") >= 0 { return PROFILE_TRUECOLOR; }
    if find(colorterm, "24bit") >= 0 { return PROFILE_TRUECOLOR; }
    if find(term, "256color") >= 0 { return PROFILE_256; }
    if term == "dumb" { return PROFILE_MONO; }
    return PROFILE_16;
}

// One environment variable's value, through the popen channel. Empty on any
// failure: a missing variable and an unreadable one mean the same thing here.
fn detail_env(name: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    let shell = if file_exists("/bin/sh") { "/bin/sh" } else { "/usr/bin/sh" };
    var cmd: u8[>..] = [];
    cmd.append(shell);
    cmd.append(" -c 'printf %s \"${");
    cmd.append(name);
    cmd.append("}\"'\0");
    let mode = "r\0";
    let stream = popen(cmd[0], mode[0]);
    if stream == 0 { return out; }
    var bytes: u8[256] = [0; 256];
    var n:     i64     = 0;
    // fgets stops at a newline or the buffer ends; printf emits neither
    if fgets(bytes[0], 256, stream) != 0 {
        while n < 256 && bytes[n] != 0 { n += 1; }
    }
    pclose(stream);
    out.append(bytes[..n]);
    return out;
}

// Reads NO_COLOR, COLORTERM and TERM from the environment. One fork per
// variable, three forks total, on the call -- never per frame.
fn detect_profile() -> u8 {
    let no_color = detail_env("NO_COLOR");
    let colorterm = detail_env("COLORTERM");
    let term = detail_env("TERM");
    return profile_from_env(no_color[..], colorterm[..], term[..]);
}

// --- degradation -------------------------------------------------------------

// The six lightness levels of xterm's 6x6x6 colour cube.
let CUBE_LEVELS: i32[6] = [0, 95, 135, 175, 215, 255];

// xterm's default palette for the 16 ANSI indices, in RGB. A 24-bit colour
// snaps to whichever of these is nearest, and an index in 16..255 walks the
// same table by way of its own nearest neighbour.
let PAL16: u32[16] = [
    0x000000, 0xcd0000, 0x00cd00, 0xcdcd00,
    0x0000ee, 0xcd00cd, 0x00cdcd, 0xe5e5e5,
    0x7f7f7f, 0xff0000, 0x00ff00, 0xffff00,
    0x5c5cff, 0xff00ff, 0x00ffff, 0xffffff,
];

fn dist2(r: i32, g: i32, b: i32, rgb: u32) -> i64 {
    let pr: i64 = ((rgb >> 16) & 0xFF) as i64 - r;
    let pg: i64 = ((rgb >> 8) & 0xFF) as i64 - g;
    let pb: i64 = (rgb & 0xFF) as i64 - b;
    return pr * pr + pg * pg + pb * pb;
}

// A 24-bit colour's nearest index in xterm's 256: the best cube entry (levels
// are not evenly spaced, so each channel snaps independently) competes with
// the best grey of the 24-step ramp. Straight squared RGB distance.
fn truecolor_to_256(col: u32) -> u32 {
    let r: i32 = ((col >> 16) & 0xFF) as i32;
    let g: i32 = ((col >> 8) & 0xFF) as i32;
    let b: i32 = (col & 0xFF) as i32;

    // per-channel nearest level
    let ri2 = nearest_level(r);
    let gi2 = nearest_level(g);
    let bi2 = nearest_level(b);
    let cube_rgb = rgb(CUBE_LEVELS[ri2] as u8, CUBE_LEVELS[gi2] as u8, CUBE_LEVELS[bi2] as u8);
    var idx: i32 = 16 + 36 * ri2 + 6 * gi2 + bi2;
    var best_d = dist2(r, g, b, cube_rgb);

    // the 24 greys: 232 + i shows 8 + 10*i
    let grey = (r + g + b) / 3;
    var gi_grey: i32 = (grey - 8) / 10;
    if gi_grey < 0 { gi_grey = 0; }
    if gi_grey > 23 { gi_grey = 23; }
    let grey_rgb_val = 8 + 10 * gi_grey;
    let grey_d = dist2(r, g, b, rgb(grey_rgb_val as u8, grey_rgb_val as u8, grey_rgb_val as u8));
    if grey_d < best_d { idx = 232 + gi_grey; best_d = grey_d; }

    return idx as u32;
}

fn nearest_level(v: i32) -> i32 {
    var best:   i32 = 0;
    var best_d: i64 = -1;
    var i:      i32 = 0;
    while i < 6 {
        let d: i64 = (CUBE_LEVELS[i] - v) as i64 * (CUBE_LEVELS[i] - v);
        if best_d < 0 || d < best_d { best_d = d; best = i; }
        i += 1;
    }
    return best;
}

// A 24-bit colour's nearest ANSI index (the 16-entry table above).
fn truecolor_to_16(col: u32) -> u32 {
    let r: i32 = ((col >> 16) & 0xFF) as i32;
    let g: i32 = ((col >> 8) & 0xFF) as i32;
    let b: i32 = (col & 0xFF) as i32;
    var best:   i32 = 7;
    var best_d: i64 = -1;
    var i:      i32 = 0;
    while i < 16 {
        let d = dist2(r, g, b, PAL16[i]);
        if best_d < 0 || d < best_d { best_d = d; best = i; }
        i += 1;
    }
    return best as u32;
}

// An index in 16..255 as its nearest of the 16: cube entries go through their
// RGB, the 24 greys through their luminance.
fn index_to_16(col: u32) -> u32 {
    let n: i32 = col as i32;
    if n < 16 { return col; }
    if n >= 232 {
        let v: u32 = (8 + 10 * (n - 232)) as u32;
        return truecolor_to_16(COLOR_TRUECOLOR | (v << 16) | (v << 8) | v);
    }
    let rem = n - 16;
    let r = CUBE_LEVELS[(rem / 36) as i32];
    let g = CUBE_LEVELS[((rem / 6) % 6) as i32];
    let b = CUBE_LEVELS[(rem % 6) as i32];
    return truecolor_to_16(COLOR_TRUECOLOR | ((r as u32) << 16) | ((g as u32) << 8) | (b as u32));
}

// `col` as the profile can show it. Indices at or below the profile pass
// through unchanged; anything finer degrades one way, deterministically, so
// the diff never sees a cell oscillate.
fn degrade(col: u32, profile: u8) -> u32 {
    if col == COLOR_DEFAULT { return col; }
    if profile >= PROFILE_TRUECOLOR { return col; }
    if profile == PROFILE_MONO { return COLOR_DEFAULT; }
    if is_truecolor(col) {
        if profile == PROFILE_256 { return truecolor_to_256(col); }
        return truecolor_to_16(col);
    }
    if profile == PROFILE_256 { return col; }
    return index_to_16(col);
}
