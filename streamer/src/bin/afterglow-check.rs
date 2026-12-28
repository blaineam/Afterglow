//! Tries a streamer without a phone: pairs, watches, moves the mouse, holds a controller, and says
//! what works, for a person and as JSON. Exit code 0 when everything asked for works, 1 when
//! something doesn't, 2 when it couldn't be tried. Built with `software-encoder`, which is for tests.
use afterglow_streamer::{client::Client, crypto::{Hello, Keys}, pair::Invitation, source::software, wire::{self, Event, Pad}};
use openh264::{decoder::Decoder, formats::YUVSource};
use std::io::{BufRead, BufReader};
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const HELP: &str = "Tries Afterglow Streamer without a phone.

  afterglow-check                starts the afterglow-streamer beside it and tries that
  afterglow-check --link CODE    tries one that is running, here or on another computer, by the
                                 text that afterglow-streamer --text shows

  --seconds N    how long to watch (12)
  --least N      the fewest pictures a second that will do (20)
  --most N       the most milliseconds from screen to decoded that will do, in the middle (60)
  --card         the graphics card has to do the encoding
  --pads         games have to see a real controller (on Windows, with ViGEmBus)
  --tone         play a tone here, and the sound has to arrive
  --hands-off    leave the mouse and the controller alone
  --pattern      the test picture instead of the screen
  --json FILE    the results, for a program";

struct Streamer { child: Child, said: Arc<Mutex<Vec<String>>>, folder: std::path::PathBuf }
impl Drop for Streamer {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = std::fs::remove_dir_all(&self.folder);
    }
}

impl Streamer {
    fn start(pattern: bool) -> Result<Streamer, String> {
        let program = std::env::current_exe().map_err(|e| e.to_string())?.with_file_name(format!("afterglow-streamer{}", std::env::consts::EXE_SUFFIX));
        let folder = std::env::temp_dir().join(format!("afterglow-check-{}", std::process::id()));
        let mut c = Command::new(&program);
        // Its own port and folder, so that one already in use here keeps its phones and its port.
        c.args(["--text", "--port", "47921", "--folder"]).arg(&folder);
        if pattern { c.arg("--pattern"); }
        // Its input stays open: every line there asks for a new code.
        let mut child = c.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().map_err(|e| format!("{} can't be started: {e}", program.display()))?;
        let said = Arc::new(Mutex::new(vec![]));
        let pipes: [Box<dyn std::io::Read + Send>; 2] = [Box::new(child.stdout.take().unwrap()), Box::new(child.stderr.take().unwrap())];
        for p in pipes {
            let s = said.clone();
            std::thread::spawn(move || for l in BufReader::new(p).lines().map_while(Result::ok) { s.lock().unwrap().push(l) });
        }
        Ok(Streamer { child, said, folder })
    }

    fn line(&self, with: &str, wait: f64) -> Option<String> {
        let start = Instant::now();
        loop {
            if let Some(l) = self.said.lock().unwrap().iter().find(|l| l.contains(with)) { return Some(l.trim().to_string()) }
            if start.elapsed().as_secs_f64() > wait { return None }
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    /// What it said, less the codes.
    fn words(&self) -> Vec<String> {
        self.said.lock().unwrap().iter().map(|l| l.trim().to_string())
            .filter(|l| !l.is_empty() && !l.starts_with("afterglow-pc:") && !l.starts_with("[OpenH264]") && !l.contains(['█', '▀', '▄'])).collect()
    }
}

/// Keyboard and mouse, sent until the streamer has seen them, as the phone does.
#[derive(Default)]
struct Hand { first: u32, waiting: Vec<Event>, at: Option<Instant> }
impl Hand {
    fn add(&mut self, e: Event) { self.waiting.push(e); self.at = None }
    fn send(&mut self, c: &Client) {
        let done = (c.seen_events.saturating_sub(self.first) as usize).min(self.waiting.len());
        self.waiting.drain(..done);
        self.first += done as u32;
        if !self.waiting.is_empty() && self.at.is_none_or(|t| t.elapsed().as_millis() >= 20) {
            c.send(&wire::pack_events(self.first, &self.waiting));
            self.at = Some(Instant::now());
        }
    }
}

#[derive(Default)]
struct Watched { frames: usize, late: Vec<f64>, undecoded: usize, wrong: usize, size: (usize, usize), contrast: u8, longest: f64, hevc: usize, key_first: bool, seconds: f64 }
impl Watched {
    fn at(&self, part: f64) -> f64 { self.late.get((self.late.len() as f64 * part) as usize).copied().unwrap_or(0.0) }
    fn rate(&self) -> f64 { self.late.len() as f64 / self.seconds.max(0.1) }
}

/// Watches for `seconds`, with the first second and a half left out of the times.
fn watch(c: &mut Client, seconds: f64, hand: &mut Hand, circle: bool, pattern: bool) -> Watched {
    let mut w = Watched::default();
    let mut decoder = Decoder::new().expect("the test decoder");
    let start = Instant::now();
    let (mut moved, mut last) = (0u32, None::<Instant>);
    while start.elapsed().as_secs_f64() < seconds && !c.over {
        // A circle, so that a real screen has something to send.
        if circle && start.elapsed().as_millis() as u32 / 8 > moved {
            let t = moved as f32 / 60.0;
            let at = |v: f32| (32768.0 + v * 12000.0) as u16;
            hand.add(Event::Move { x: at(t.cos()), y: at(t.sin()) });
            moved = start.elapsed().as_millis() as u32 / 8;
        }
        hand.send(c);
        for f in c.poll() {
            if w.frames == 0 { w.key_first = f.key }
            w.frames += 1;
            w.hevc += f.hevc as usize;
            let warm = start.elapsed().as_secs_f64() > 1.5;
            if !f.hevc {
                match decoder.decode(&f.bytes) {
                    Ok(Some(y)) => {
                        w.size = y.dimensions();
                        if w.frames % 30 == 1 {
                            let some: Vec<u8> = (0..w.size.1).step_by(40).flat_map(|r| (0..w.size.0).step_by(40).map(move |x| (r, x))).map(|(r, x)| y.y()[r * y.strides().0 + x]).collect();
                            w.contrast = w.contrast.max(some.iter().max().unwrap_or(&0) - some.iter().min().unwrap_or(&0));
                        }
                        if pattern && f.number > 100 && software::read(y.y(), y.strides().0, w.size.0) == 0 { w.wrong += 1 }
                    }
                    _ => { w.undecoded += 1; continue }
                }
            }
            if warm {
                if let Some(l) = last { w.longest = f64::max(w.longest, l.elapsed().as_secs_f64() * 1000.0) }
                last = Some(Instant::now());
                w.late.push(c.host_now().unwrap_or(0).saturating_sub(f.captured) as f64 / 1000.0);
            }
        }
    }
    w.seconds = start.elapsed().as_secs_f64() - 1.5;
    w.late.sort_by(f64::total_cmp);
    w
}

/// What this computer's own programs see of the mouse and the controllers.
#[cfg(windows)]
mod here {
    use windows::Win32::Foundation::POINT;
    use windows::Win32::UI::HiDpi::{SetProcessDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2};
    use windows::Win32::UI::Input::XboxController::{XInputGetState, XINPUT_STATE};
    use windows::Win32::UI::WindowsAndMessaging::{GetCursorPos, GetSystemMetrics, SetCursorPos, SM_CXSCREEN, SM_CYSCREEN};

    pub fn begin() { unsafe { let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2); } }
    fn raw() -> Option<(i32, i32)> {
        let mut p = POINT::default();
        unsafe { GetCursorPos(&mut p) }.ok().map(|_| (p.x, p.y))
    }
    /// The pointer's place on the main screen, 0 to 1 each way.
    pub fn mouse() -> Option<(f32, f32)> {
        let (x, y) = raw()?;
        let (w, h) = unsafe { (GetSystemMetrics(SM_CXSCREEN), GetSystemMetrics(SM_CYSCREEN)) };
        Some((x as f32 / w.max(1) as f32, y as f32 / h.max(1) as f32))
    }
    pub fn keep_mouse() -> impl FnOnce() {
        let was = raw();
        move || if let Some((x, y)) = was { unsafe { let _ = SetCursorPos(x, y); } }
    }
    /// The buttons and the right stick of each controller that a game would find.
    pub fn pads() -> Vec<(u16, i16, i16)> {
        (0..4).filter_map(|i| {
            let mut s = XINPUT_STATE::default();
            (unsafe { XInputGetState(i, &mut s) } == 0).then_some((s.Gamepad.wButtons.0, s.Gamepad.sThumbRX, s.Gamepad.sThumbRY))
        }).collect()
    }
    pub fn tone() { let _ = unsafe { windows::Win32::System::Diagnostics::Debug::Beep(440, 1500) }; }
}
#[cfg(not(windows))]
mod here {
    pub fn begin() {}
    pub fn mouse() -> Option<(f32, f32)> { None }
    pub fn keep_mouse() -> impl FnOnce() { || {} }
    pub fn pads() -> Vec<(u16, i16, i16)> { vec![] }
    pub fn tone() {}
}

#[derive(PartialEq, Clone, Copy)]
enum Found { Pass, Fail, Skip }
use Found::*;

struct Report(Vec<(&'static str, Found, String)>);
impl Report {
    fn add(&mut self, what: &'static str, r: Found, detail: impl Into<String>) {
        let detail = detail.into();
        println!("{}  {what}: {detail}", match r { Pass => "ok   ", Fail => "FAIL ", Skip => "-    " });
        self.0.push((what, r, detail));
    }
    fn is(&mut self, what: &'static str, good: bool, detail: impl Into<String>) { self.add(what, if good { Pass } else { Fail }, detail) }
}

fn quoted(s: &str) -> String {
    let mut o = String::from("\"");
    for c in s.chars() {
        match c {
            '"' => o += "\\\"",
            '\\' => o += "\\\\",
            c if (c as u32) < 32 => o += &format!("\\u{:04x}", c as u32),
            c => o.push(c),
        }
    }
    o + "\""
}

fn main() {
    let r = run();
    std::process::exit(match r { Ok(true) => 0, Ok(false) => 1, Err(e) => { eprintln!("Couldn't be tried: {e}"); 2 } })
}

fn run() -> Result<bool, String> {
    let (mut link, mut seconds, mut least, mut most) = (None, 12.0f64, 20.0f64, 60.0f64);
    let (mut card, mut need_pads, mut tone, mut hands_off, mut pattern, mut json) = (false, false, false, false, false, None);
    let mut a = std::env::args().skip(1);
    while let Some(o) = a.next() {
        let mut value = || a.next().ok_or(format!("{o} needs a value"));
        let number = |v: String| v.parse::<f64>().map_err(|_| format!("{o} needs a number"));
        match o.as_str() {
            "--link" => link = Some(value()?),
            "--seconds" => seconds = number(value()?)?.clamp(4.0, 3600.0),
            "--least" => least = number(value()?)?,
            "--most" => most = number(value()?)?,
            "--json" => json = Some(value()?),
            "--card" => card = true,
            "--pads" => need_pads = true,
            "--tone" => tone = true,
            "--hands-off" => hands_off = true,
            "--pattern" => pattern = true,
            "-h" | "--help" => { println!("{HELP}"); return Ok(true) }
            _ => return Err(format!("{o} isn't an option. Try --help.")),
        }
    }
    here::begin();
    let local = link.is_none();
    let streamer = if local { Some(Streamer::start(pattern)?) } else { None };
    let link = match (&streamer, link) {
        (Some(s), _) => s.line("afterglow-pc:", 10.0).ok_or_else(|| format!("the streamer gave no code. It said: {}", s.words().join(" / ")))?,
        (_, Some(l)) => l,
        _ => unreachable!(),
    };
    let i = Invitation::parse(link.trim()).ok_or("that isn't a pairing code")?;
    // The streamer beside this one is reached here, whatever the firewall says of its other addresses.
    let to = if local { vec![([127, 0, 0, 1], 47921).into()] } else { i.addresses.clone() };
    let hello = |hevc| Hello { time: 0, width: 1920, height: 1080, fps: 60, hevc, max_kbps: 30_000, name: "Check".into() };
    let phone = Keys::new();
    let mut r = Report(vec![]);

    let mut c = match Client::join(&phone, &i.host, &to, Some(&i.secret), &hello(false)) {
        Ok(c) => c,
        Err(e) => return Err(format!("the streamer didn't answer ({e})")),
    };
    r.add("Pairing", Pass, format!("{} let a new phone in with the code", c.host_name));

    let put_back = here::keep_mouse();
    let mut hand = Hand::default();
    let w = {
        if tone { std::thread::spawn(|| { std::thread::sleep(Duration::from_secs(2)); here::tone() }); }
        watch(&mut c, seconds, &mut hand, !hands_off, pattern)
    };
    let encoder = streamer.as_ref().and_then(|s| s.line("Encoding with", 0.0));
    if w.frames == 0 {
        let why = streamer.as_ref().and_then(|s| s.line("Can't show the screen", 0.5).or_else(|| s.line("The screen stopped", 0.0)));
        r.add("Picture", Fail, why.unwrap_or("none came. Is someone signed in to this computer, with its screen on and unlocked?".into()));
    } else {
        r.is("Picture", w.undecoded * 100 <= w.frames && w.wrong == 0 && w.key_first,
             format!("{} pictures of {} x {}, {} that couldn't be decoded{}", w.frames, w.size.0, w.size.1, w.undecoded, if pattern { format!(", {} without the test picture's number", w.wrong) } else { String::new() }));
        r.is("Not black", w.contrast > 8, format!("{} of 255 between its darkest and lightest", w.contrast));
        let rate = format!("{:.1} a second, longest wait {:.0} ms", w.rate(), w.longest);
        // A screen where nothing moves sends next to nothing, and that is right.
        if hands_off && !pattern { r.add("Pictures a second", Skip, rate + ", not judged with nothing moving") } else { r.is("Pictures a second", w.rate() >= least, format!("{rate} (at least {least:.0} wanted)")) }
        r.is("Delay", !w.late.is_empty() && w.at(0.5) <= most, format!("screen to decoded: middle {:.1} ms, 95% {:.1} ms, 99% {:.1} ms (at most {most:.0} wanted in the middle)", w.at(0.5), w.at(0.95), w.at(0.99)));
    }
    let n = c.numbers.clone();
    r.is("Network", n.lost_frames * 50 <= w.frames as u64, format!("{:.1} ms there and back, {} of {} packets lost, {} pictures given up, {:.1} Mbit/s allowed", n.round_trip as f64 / 1000.0, n.lost_packets, n.packets + n.lost_packets, n.lost_frames, n.host_kbps as f64 / 1000.0));
    match &encoder {
        Some(e) => { let on = e.contains("graphics card"); if card { r.is("Graphics card", on, e.clone()) } else { r.add("Graphics card", if on { Pass } else { Skip }, e.clone()) } }
        None if card => r.add("Graphics card", Fail, "can only be told where the streamer runs"),
        None => {}
    }
    let silence = streamer.as_ref().and_then(|s| s.line("No sound", 0.0));
    let sound = format!("{} pieces of 5 ms, loudest {:.0}%{}", n.audio, c.loudest as f64 / 327.68, silence.map(|s| format!(". {s}")).unwrap_or_default());
    if tone { r.is("Sound", c.loudest > 100, sound) } else { r.add("Sound", if c.loudest > 0 { Pass } else { Skip }, sound) }

    // Input, as this computer's own programs see it.
    if hands_off || !local || !cfg!(windows) {
        r.add("Mouse", Skip, "not read back");
        r.add("Controller", Skip, format!("not read back; games there see {}", if c.pads { "a real controller" } else { "keys and the mouse" }));
        if need_pads { r.is("Real controller", c.pads, if c.pads { "yes" } else { "no" }) }
    } else {
        let near = |a: (f32, f32), b: (f32, f32)| (a.0 - b.0).abs() < 0.01 && (a.1 - b.1).abs() < 0.01;
        let mut got = 0;
        for at in [(0.25f32, 0.25f32), (0.75, 0.6), (0.5, 0.5)] {
            hand.add(Event::Move { x: (at.0 * 65535.0) as u16, y: (at.1 * 65535.0) as u16 });
            let t = Instant::now();
            while t.elapsed().as_millis() < 1000 {
                hand.send(&c);
                c.poll();
                if here::mouse().is_some_and(|m| near(m, at)) { got += 1; break }
            }
        }
        r.is("Mouse", got == 3, format!("reached {got} of 3 places"));
        // The right stick and its button: next to nothing outside a game listens to those.
        const R3: u16 = 0x0080;
        let (mut seen, mut let_go, mut sequence) = (None, false, 1u32);
        let mut hold = |c: &mut Client, buttons: u16, x: i16, wait: u128, done: &mut dyn FnMut() -> bool| {
            let t = Instant::now();
            while t.elapsed().as_millis() < wait {
                c.send(&Pad { index: 0, sequence, connected: true, buttons, triggers: [0; 2], sticks: [0, 0, x, 0] }.pack());
                sequence += 1;
                let until = Instant::now() + Duration::from_millis(8);
                while Instant::now() < until { c.poll(); }
                if done() { return }
            }
        };
        if c.pads {
            let t = Instant::now();
            hold(&mut c, R3, 12000, 6000, &mut || { seen = here::pads().into_iter().find(|p| p.0 & R3 != 0 && (p.1 as i32 - 12000).abs() < 400); seen.is_some() });
            let took = t.elapsed().as_millis();
            hold(&mut c, 0, 0, 1000, &mut || { let_go = here::pads().iter().all(|p| p.0 & R3 == 0); let_go });
            c.send(&Pad { index: 0, sequence: u32::MAX / 2, connected: false, buttons: 0, triggers: [0; 2], sticks: [0; 4] }.pack());
            r.is("Controller", seen.is_some() && let_go, if seen.is_none() { "no game would see it".into() } else if !let_go { "seen, but it wasn't let go".to_string() } else { format!("games see an Xbox controller, plugged in and moved within {took} ms") });
        } else {
            r.add("Controller", if need_pads { Fail } else { Skip }, "ViGEmBus isn't installed, so the phone's controller presses keys. Not tried, because the keys would go to whatever is open");
        }
    }
    c.send(&[wire::BYE]);
    put_back();
    std::thread::sleep(Duration::from_millis(600));

    let other = Client::join(&Keys::new(), &i.host, &to, Some(&i.secret), &hello(false));
    r.is("Used code", other.is_err(), if other.is_err() { "lets nobody else in" } else { "let a second phone in" });
    match Client::join(&phone, &i.host, &to, None, &hello(true)) {
        Err(_) => r.add("Coming back", Fail, "the paired phone got no answer without the code"),
        Ok(mut c) => {
            let w = watch(&mut c, 4.0, &mut Hand::default(), !hands_off, false);
            c.send(&[wire::BYE]);
            r.is("Coming back", w.frames > 0 && w.key_first, format!("the paired phone needs no code; {} pictures", w.frames));
            r.add("HEVC", if w.hevc > 0 { Pass } else { Skip }, if w.hevc > 0 { format!("{} pictures, middle {:.1} ms to arrive. Not decoded here; the phone does that", w.hevc, w.at(0.5)) } else { "this computer sends H.264 instead".into() });
        }
    }

    let good = r.0.iter().all(|c| c.1 != Fail);
    println!("\n{}", if good { "Everything asked for works." } else { "Something doesn't work." });
    let words = streamer.as_ref().map(|s| s.words()).unwrap_or_default();
    if !good { for l in &words { println!("  streamer: {l}") } }
    if let Some(path) = json {
        let checks: Vec<String> = r.0.iter().map(|(w, s, d)| format!("    {{\"check\": {}, \"result\": \"{}\", \"detail\": {}}}", quoted(w), match s { Pass => "pass", Fail => "fail", Skip => "skipped" }, quoted(d))).collect();
        let said: Vec<String> = words.iter().map(|l| quoted(l)).collect();
        let text = format!("{{\n  \"passed\": {good},\n  \"system\": \"{}\",\n  \"checks\": [\n{}\n  ],\n  \"middle_ms\": {:.1},\n  \"p95_ms\": {:.1},\n  \"p99_ms\": {:.1},\n  \"pictures_per_second\": {:.1},\n  \"streamer\": [{}]\n}}\n",
                           std::env::consts::OS, checks.join(",\n"), w.at(0.5), w.at(0.95), w.at(0.99), w.rate(), said.join(", "));
        std::fs::write(&path, text).map_err(|e| format!("{path} can't be written: {e}"))?;
    }
    Ok(good)
}
