// 08 -- colour profiles: what the terminal can show.
//
// Since v2026.4 the framework reads NO_COLOR, COLORTERM and TERM and degrades
// every frame to what the terminal can show, at emit time. This demo draws
// the same ramp four times -- once per profile -- so the degradation is
// visible side by side no matter what terminal you are in. The status bar
// shows the profile detection answered for this terminal.
//
//   goose run 08_colors.goose
//   1 16 colours   2 256 colours   3 truecolor   0 mono   d detect   q quit

import std;
import tui from "..";
import ._harness;

struct State { profile: u8, detected: u8 }

fn main() {
    var t = tui::term();
    var app = tui::app();
    var c = tui::canvas(80, 24);
    var st = State { profile: tui::PROFILE_TRUECOLOR, detected: tui::detect_profile() };

    harness::play(app, t, c) { cv, ev =>
        if tui::key_is(ev, 'q') { tui::quit(app); }
        if tui::key_is(ev, '1') { st.profile = tui::PROFILE_16; }
        if tui::key_is(ev, '2') { st.profile = tui::PROFILE_256; }
        if tui::key_is(ev, '3') { st.profile = tui::PROFILE_TRUECOLOR; }
        if tui::key_is(ev, '0') { st.profile = tui::PROFILE_MONO; }
        if tui::key_is(ev, 'd') { st.detected = tui::detect_profile(); }
        draw(cv, app, st);
    };
}

// One row of the ramp: 64 steps from black through full colour and back.
fn ramp(c: tui::Canvas&, r: tui::Rect, which: u8, y: i32, h: i32) {
    if r.h <= 0 { return; }
    let steps = 64;
    var x: i32 = r.x;
    let x1 = r.x + r.w;
    var i: i64 = 0;
    while x < x1 {
        let t: i32 = ((i * 510) / (steps - 1)) as i32;
        let v: i32 = if t <= 255 { t } else { 510 - t };
        let col = tui::rgb(v as u8, (v / 2) as u8, (255 - v) as u8);
        let shown = tui::degrade(col, which);
        let s = tui::style(shown, shown);
        var yy = y;
        while yy < y + h && yy < r.y + r.h {
            tui::put_ascii(c, x, yy, ' ', s);
            yy += 1;
        }
        x += 1;
        i += 1;
    }
}

fn profile_name(p: u8) -> const u8[:] {
    if p == tui::PROFILE_MONO { return "mono"; }
    if p == tui::PROFILE_16 { return "16"; }
    if p == tui::PROFILE_256 { return "256"; }
    return "truecolor";
}

fn draw(c: tui::Canvas&, app: tui::App&, st: State&) {
    let th = app.theme;
    let all = tui::rect(0, 0, c.w, c.h);
    let body, footer = tui::split_v(all, c.h - 1);
    let inner = tui::panel(c, body, " colour profiles ", th);

    var head: u8[>..] = [];
    format(head, " terminal reports: ", profile_name(st.detected),
           "   (d re-detects; keys 1 2 3 0 switch the emit profile)");
    tui::draw_text(c, inner, inner.x + 1, inner.y + 1, head[..], tui::th_text(th));

    let bars:  const u8[:][4] = [" truecolor ", " 256-colour degradation ", " 16-colour degradation ", " mono "];
    let which: u8[4]          = [tui::PROFILE_TRUECOLOR, tui::PROFILE_256, tui::PROFILE_16, tui::PROFILE_MONO];
    var row = inner.y + 3;
    var i: i32 = 0;
    while i < 4 {
        tui::draw_text(c, inner, inner.x + 1, row, bars[i], tui::th_dim(th));
        ramp(c, inner, which[i], row + 1, 2);
        row += 4;
        i += 1;
    }

    var foot: u8[>..] = [];
    format(foot, " q quit   profile ", profile_name(st.profile),
           "   detected ", profile_name(st.detected), " ");
    tui::status(c, footer, foot[..], "08", th);
}
