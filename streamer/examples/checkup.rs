//! The released streamer on a real Windows desktop, tried from the same machine: pairing, the
//! screen's picture, sound, the controller as keys and mouse, the keyboard, and the time from a
//! button to the changed picture. It takes over the screen, keyboard and mouse for half a minute.
//!
//!   checkup [STREAMER.exe] [--keep-picture FILE.bmp]
//!
//! `scene.ps1` must be beside this program. Needs `--features software-encoder`, to decode.
#[cfg(not(feature = "software-encoder"))]
fn main() {
    eprintln!("Build with --features software-encoder.");
    std::process::exit(2);
}

#[cfg(feature = "software-encoder")]
fn main() {
    std::process::exit(if check::run() { 0 } else { 1 });
}

#[cfg(feature = "software-encoder")]
mod check {
    use afterglow_streamer::client::Client;
    use afterglow_streamer::crypto::{Hello, Keys};
    use afterglow_streamer::input::keys::button::*;
    use afterglow_streamer::pair::Invitation;
    use afterglow_streamer::wire::{self, Event, Pad};
    use openh264::formats::YUVSource;
    use std::io::{BufRead, BufReader};
    use std::net::SocketAddr;
    use std::path::PathBuf;
    use std::process::{Child, Command, Stdio};
    use std::sync::{Arc, Mutex};
    use std::time::{Duration, Instant};

    const PORT: u16 = 47940;

    /// Stops the streamer and the window however the check ends.
    struct Ended(Child);
    impl Drop for Ended {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }

    /// The last decoded picture, at the middle of each quarter.
    #[derive(Default, Clone)]
    struct Seen {
        luma: [[u8; 3]; 4],
        size: (usize, usize),
        picture: Vec<u8>,
    }

    struct Player {
        client: Client,
        decoder: openh264::decoder::Decoder,
        seen: Seen,
        frames: u32,
        undecoded: u32,
        received: Vec<u64>,
        decoded: Vec<u64>,
        pad: Pad,
        sent_pad: Instant,
        next_event: u32,
        keep_picture: bool,
    }

    impl Player {
        /// Plays for `time`, sending the controller every 8 ms, until `done` says so.
        fn play(&mut self, time: Duration, mut done: impl FnMut(&Seen) -> bool) -> bool {
            let start = Instant::now();
            while start.elapsed() < time && !self.client.over {
                if self.sent_pad.elapsed() >= Duration::from_millis(8) {
                    self.send_pad();
                }
                for f in self.client.poll() {
                    self.received.push(self.client.host_now().unwrap_or(0).saturating_sub(f.captured));
                    let Ok(Some(y)) = self.decoder.decode(&f.bytes) else {
                        self.undecoded += 1;
                        continue;
                    };
                    self.frames += 1;
                    self.decoded.push(self.client.host_now().unwrap_or(0).saturating_sub(f.captured));
                    let (w, h) = y.dimensions();
                    let (sy, su, sv) = y.strides();
                    self.seen.size = (w, h);
                    for q in 0..4 {
                        let (x, row) = (w / 4 + (q % 2) * w / 2, h / 4 + (q / 2) * h / 2);
                        self.seen.luma[q] = [y.y()[row * sy + x], y.u()[row / 2 * su + x / 2], y.v()[row / 2 * sv + x / 2]];
                    }
                    if self.keep_picture {
                        let mut rgb = vec![0; w * h * 3];
                        y.write_rgb8(&mut rgb);
                        self.seen.picture = rgb;
                    }
                    if done(&self.seen) {
                        return true;
                    }
                }
            }
            false
        }

        fn send_pad(&mut self) {
            self.pad.sequence += 1;
            self.pad.connected = true;
            self.client.send(&self.pad.pack());
            self.sent_pad = Instant::now();
        }

        fn wait(&mut self, ms: u64) {
            self.play(Duration::from_millis(ms), |_| false);
        }

        /// Keyboard and mouse, again until the streamer has seen them.
        fn events(&mut self, events: &[Event]) -> bool {
            let first = self.next_event;
            self.next_event += events.len() as u32;
            for _ in 0..50 {
                self.client.send(&wire::pack_events(first, events));
                self.wait(30);
                if self.client.seen_events.wrapping_sub(self.next_event) as i32 >= 0 {
                    return true;
                }
            }
            false
        }
    }

    struct Results(Vec<bool>);
    impl Results {
        fn say(&mut self, ok: bool, what: &str, detail: impl std::fmt::Display) {
            println!("{} {what}: {detail}", if ok { "PASS" } else { "FAIL" });
            self.0.push(ok);
        }
    }

    fn beside(name: &str) -> PathBuf {
        std::env::current_exe().unwrap().with_file_name(name)
    }

    fn lines_of(log: &PathBuf) -> Vec<String> {
        std::fs::read_to_string(log).unwrap_or_default().lines().map(str::to_string).collect()
    }

    fn middle_and_95(mut a: Vec<u64>) -> String {
        if a.is_empty() {
            return "nothing measured".into();
        }
        a.sort();
        let at = |p: f64| a[((a.len() as f64 * p) as usize).min(a.len() - 1)] as f64 / 1000.0;
        format!("middle {:.1} ms, 95% {:.1} ms, most {:.1} ms ({} times)", at(0.5), at(0.95), at(1.0), a.len())
    }

    fn save_bmp(path: &str, seen: &Seen) -> std::io::Result<()> {
        let (w, h) = seen.size;
        let row = (w * 3 + 3) & !3;
        let mut b = b"BM".to_vec();
        for v in [54 + row * h, 0, 54, 40, w, h] {
            b.extend((v as u32).to_le_bytes());
        }
        b.extend([1, 0, 24, 0]);
        b.extend([0; 24]);
        for y in (0..h).rev() {
            let start = b.len();
            for p in seen.picture[y * w * 3..(y + 1) * w * 3].chunks(3) {
                b.extend([p[2], p[1], p[0]]);
            }
            b.resize(start + row, 0);
        }
        std::fs::write(path, b)
    }

    pub fn run() -> bool {
        let mut args = std::env::args().skip(1);
        let (mut streamer, mut picture) = (beside("afterglow-streamer.exe"), None);
        while let Some(a) = args.next() {
            match a.as_str() {
                "--keep-picture" => picture = args.next(),
                _ => streamer = a.into(),
            }
        }
        let folder = std::env::temp_dir().join(format!("afterglow-checkup-{}", std::process::id()));
        let _ = std::fs::create_dir_all(&folder);
        let ok = checks(streamer, picture, &folder);
        let _ = std::fs::remove_dir_all(&folder);
        ok
    }

    fn checks(streamer: PathBuf, picture: Option<String>, folder: &PathBuf) -> bool {
        let mut r = Results(vec![]);
        let log = folder.join("scene.log");

        let mut host = Ended(
            Command::new(&streamer).args(["--text", "--port", &PORT.to_string(), "--folder"]).arg(folder)
                .stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::inherit()).spawn()
                .unwrap_or_else(|e| panic!("{} can't be run: {e}", streamer.display())),
        );
        let said = Arc::new(Mutex::new(Vec::<String>::new()));
        let (into, out) = (said.clone(), host.0.stdout.take().unwrap());
        std::thread::spawn(move || {
            for line in BufReader::new(out).lines().map_while(Result::ok) {
                into.lock().unwrap().push(line);
            }
        });

        let mut scene = Command::new("powershell");
        scene.args(["-NoProfile", "-ExecutionPolicy", "Bypass", "-File"]).arg(beside("scene.ps1")).arg("-Log").arg(&log).arg("-Tone");
        let _scene = Ended(scene.stdin(Stdio::null()).stdout(Stdio::inherit()).stderr(Stdio::inherit()).spawn().expect("powershell"));
        let started = Instant::now();
        while !lines_of(&log).iter().any(|l| l.starts_with("ready")) && started.elapsed() < Duration::from_secs(60) {
            std::thread::sleep(Duration::from_millis(100));
        }
        let ready = lines_of(&log).first().cloned().unwrap_or_default();
        r.say(ready.starts_with("ready"), "window on the screen", &ready);

        let link = |said: &Mutex<Vec<String>>| said.lock().unwrap().iter().find_map(|l| Invitation::parse(l.trim()));
        while link(&said).is_none() && started.elapsed() < Duration::from_secs(70) {
            std::thread::sleep(Duration::from_millis(100));
        }
        let Some(code) = link(&said) else {
            r.say(false, "pairing code", format!("none; the streamer said {:?}", said.lock().unwrap()));
            return false;
        };
        let address: SocketAddr = ([127, 0, 0, 1], PORT).into();
        let hello = Hello { time: 0, width: 1920, height: 1080, fps: 60, hevc: false, max_kbps: 30_000, name: "Checkup".into() };
        let phone = Keys::new();
        let stranger = Keys::new();
        r.say(Client::join(&stranger, &code.host, &[address], None, &hello).is_err(), "a phone without the code is not answered", "");
        let client = match Client::join(&phone, &code.host, &[address], Some(&code.secret), &hello) {
            Ok(c) => c,
            Err(e) => {
                r.say(false, "pairing", e);
                return false;
            }
        };
        r.say(true, "pairing", format!("joined {}", client.host_name));
        r.say(Client::join(&stranger, &code.host, &[address], Some(&code.secret), &hello).is_err(), "the code works once", "");

        let mut p = Player {
            client, decoder: openh264::decoder::Decoder::new().unwrap(), seen: Default::default(), frames: 0, undecoded: 0,
            received: vec![], decoded: vec![], pad: Default::default(), sent_pad: Instant::now(), next_event: 0, keep_picture: false,
        };
        p.wait(2000);
        // A click in the white quarter gives the window the keyboard, as a person would.
        p.events(&[Event::Move { x: 49152, y: 49152 }, Event::Button { button: 0, down: true }, Event::Button { button: 0, down: false }]);
        p.wait(500);

        // The picture: BT.709 video range, red, green, blue and white in their places.
        p.received.clear();
        p.decoded.clear();
        let before = p.frames;
        p.keep_picture = picture.is_some();
        p.wait(5000);
        p.keep_picture = false;
        let frames = p.frames - before;
        r.say(frames > 50, "frames", format!("{frames} decoded in 5 s at {}x{}, {} not decodable", p.seen.size.0, p.seen.size.1, p.undecoded));
        let want = [[63, 102, 240], [173, 42, 26], [32, 240, 118], [235, 128, 128]];
        let near = (0..4).all(|q| (0..3).all(|i| p.seen.luma[q][i].abs_diff(want[q][i]) <= 12));
        r.say(near, "the screen's colours are in their places", format!("{:?}", p.seen.luma));
        println!("     captured to received: {}", middle_and_95(p.received.clone()));
        println!("     captured to decoded:  {}", middle_and_95(p.decoded.clone()));
        if let Some(path) = &picture {
            if let Err(e) = save_bmp(path, &p.seen) {
                println!("     picture not kept: {e}");
            }
        }

        // Sound: what the speakers play must arrive.
        let no_sound = said.lock().unwrap().iter().find(|l| l.starts_with("No sound")).cloned();
        match no_sound {
            Some(why) => println!("SKIP sound: {why}"),
            None => r.say(p.client.numbers.audio > 200 && p.client.numbers.loudest > 500, "sound",
                format!("{} packets, loudest sample {}", p.client.numbers.audio, p.client.numbers.loudest)),
        }

        // The controller, played as keys: what the window receives. Windows names both Shifts 16
        // and both Controls 17; 1001 and 1002 are the mouse's buttons.
        let held = Pad::default();
        let buttons = |b| Pad { buttons: b, ..held };
        let cases: [(&str, Pad, u32); 20] = [
            ("left stick up", Pad { sticks: [0, 30000, 0, 0], ..held }, 87),
            ("left stick down", Pad { sticks: [0, -30000, 0, 0], ..held }, 83),
            ("left stick left", Pad { sticks: [-30000, 0, 0, 0], ..held }, 65),
            ("left stick right", Pad { sticks: [30000, 0, 0, 0], ..held }, 68),
            ("pad up", buttons(UP), 38), ("pad down", buttons(DOWN), 40), ("pad left", buttons(LEFT), 37), ("pad right", buttons(RIGHT), 39),
            ("A", buttons(A), 32), ("B", buttons(B), 27), ("X", buttons(X), 82), ("Y", buttons(Y), 69),
            ("LB", buttons(LB), 81), ("RB", buttons(RB), 70), ("Start", buttons(START), 13), ("Select", buttons(BACK), 9),
            ("left stick press", buttons(L3), 16), ("right stick press", buttons(R3), 17),
            ("right trigger", Pad { triggers: [0, 255], ..held }, 1001),
            ("left trigger", Pad { triggers: [255, 0], ..held }, 1002),
        ];
        let mut wrong = vec![];
        for (name, pad, key) in cases {
            let from = lines_of(&log).len();
            p.pad = Pad { sequence: p.pad.sequence, ..pad };
            p.wait(150);
            p.pad = Pad { sequence: p.pad.sequence, ..held };
            p.wait(150);
            let new: Vec<String> = lines_of(&log).split_off(from);
            let (down, up) = (format!("down {key}"), format!("up {key}"));
            if !new.contains(&down) || !new.contains(&up) {
                wrong.push(format!("{name}: {new:?}"));
            }
        }
        r.say(wrong.is_empty(), "controller buttons and sticks press keys and let go", if wrong.is_empty() { "all 20".into() } else { wrong.join("; ") });

        p.events(&[Event::Move { x: 32768, y: 16384 }]);
        p.wait(200);
        let from = lines_of(&log).len();
        p.pad.sticks = [0, 0, 20000, 0];
        p.wait(500);
        p.pad.sticks = [0; 4];
        p.wait(200);
        let at: Vec<i32> = lines_of(&log).split_off(from).iter().filter_map(|l| l.strip_prefix("move ")?.split(' ').next()?.parse().ok()).collect();
        let moved = at.last().zip(at.first()).map(|(b, a)| b - a).unwrap_or(0);
        r.say(moved > 30, "right stick moves the mouse", format!("{moved} points right in half a second"));

        // A phone that goes quiet with a key held: the streamer lets go.
        let from = lines_of(&log).len();
        p.pad.sticks = [0, 30000, 0, 0];
        p.wait(200);
        let quiet = Instant::now();
        while quiet.elapsed() < Duration::from_millis(1500) {
            p.client.poll();
        }
        let new = lines_of(&log).split_off(from);
        r.say(new.contains(&"up 87".to_string()), "a held key is let go when the phone goes quiet", "");
        p.pad.sticks = [0; 4];
        p.wait(300);

        // The phone's own keyboard and mouse.
        let from = lines_of(&log).len();
        let sent = p.events(&[
            Event::Key { usage: 0x1d, down: true }, Event::Key { usage: 0x1d, down: false }, Event::Char('é'),
            Event::Wheel { dx: 0, dy: 120 }, Event::Move { x: 16384, y: 16384 },
        ]);
        p.wait(300);
        let new = lines_of(&log).split_off(from);
        let has = |s: &str| new.iter().any(|l| l == s);
        let (w, h) = (p.seen.size.0 as i32, p.seen.size.1 as i32);
        let placed = new.iter().rev().find_map(|l| l.strip_prefix("move ")).and_then(|s| s.split_once(' '))
            .and_then(|(x, y)| Some((x.parse::<i32>().ok()?, y.parse::<i32>().ok()?)));
        r.say(sent && has("down 90") && has("up 90"), "keyboard key", "Z");
        r.say(has("char 233"), "typed character", "é");
        r.say(has("wheel 120"), "mouse wheel", "one notch");
        r.say(placed.is_some_and(|(x, y)| (x - w / 4).abs() <= 3 && (y - h / 4).abs() <= 3), "mouse goes where it is put", format!("{placed:?} on {w}x{h}"));

        // A button to the changed picture: A turns the red quarter white.
        p.wait(500);
        let mut times = vec![];
        let mut missed = 0;
        for i in 0..30u64 {
            let start = Instant::now();
            p.pad.buttons = A;
            p.send_pad();
            if p.play(Duration::from_secs(2), |s| s.luma[0][0] > 180) {
                times.push(start.elapsed().as_micros() as u64);
            } else {
                missed += 1;
            }
            p.pad.buttons = 0;
            p.send_pad();
            p.play(Duration::from_secs(2), |s| s.luma[0][0] < 120);
            // A different moment in the screen's refresh each time.
            p.wait(100 + i * 7 % 17);
        }
        r.say(missed == 0, "button to changed picture, decoded", middle_and_95(times));
        let n = p.client.numbers.clone();
        println!("     {n:?}");

        p.client.send(&[wire::BYE]);
        std::thread::sleep(Duration::from_millis(500));
        r.say(Client::join(&phone, &code.host, &[address], None, &hello).is_ok_and(|c| {
            c.send(&[wire::BYE]);
            true
        }), "a paired phone joins again without the code", "");

        println!("\nThe streamer said:");
        for l in said.lock().unwrap().iter().filter(|l| !l.contains(['█', '▀', '▄']) && !l.contains("afterglow-pc:") && !l.trim().is_empty()) {
            println!("     {l}");
        }
        let failed = r.0.iter().filter(|ok| !**ok).count();
        println!("\n{} passed, {failed} failed", r.0.len() - failed);
        failed == 0
    }
}
