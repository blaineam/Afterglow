//! Joins a streamer as a phone would and measures: `cargo run --release --example probe -- LINK SECONDS`.
//! With `software-encoder` it decodes H.264 too, and reads the test picture's number back.
use afterglow_streamer::{client::Client, crypto::{Hello, Keys}, pair::Invitation, wire};
use std::time::Instant;

fn main() {
    let mut a = std::env::args().skip(1);
    let link = Invitation::parse(&a.next().expect("a pairing link")).expect("a pairing link");
    let seconds: f64 = a.next().and_then(|s| s.parse().ok()).unwrap_or(10.0);
    let kbps = a.next().and_then(|s| s.parse().ok()).unwrap_or(30_000);
    let hello = Hello { time: 0, width: 1920, height: 1080, fps: 60, hevc: false, max_kbps: kbps, name: "Probe".into() };
    let mut c = Client::join(&Keys::new(), &link.host, &link.addresses, Some(&link.secret), &hello).expect("no answer");
    println!("Joined {}", c.host_name);
    #[cfg(feature = "software-encoder")]
    let mut decoder = openh264::decoder::Decoder::new().unwrap();
    #[allow(unused_mut)]
    let (mut whole, mut decoded, mut wrong, mut bytes) = (vec![], vec![], 0, 0usize);
    // Moves the mouse in a circle, so that a real screen has something to send.
    let moves = std::env::args().nth(4).is_some();
    let mut moved = 0u32;
    let start = Instant::now();
    while start.elapsed().as_secs_f64() < seconds && !c.over {
        if moves && start.elapsed().as_millis() as u32 / 8 > moved {
            let t = moved as f32 / 60.0;
            let at = |v: f32| (32768.0 + v * 12000.0) as u16;
            c.send(&wire::pack_events(moved, &[wire::Event::Move { x: at(t.cos()), y: at(t.sin()) }]));
            moved += 1;
        }
        for f in c.poll() {
            bytes += f.bytes.len();
            let warm = start.elapsed().as_secs_f64() > 1.5;
            if warm { whole.push(c.host_now().unwrap_or(0).saturating_sub(f.captured)) }
            #[cfg(feature = "software-encoder")]
            {
                use openh264::formats::YUVSource;
                if let Ok(Some(y)) = decoder.decode(&f.bytes) {
                    let n = afterglow_streamer::source::software::read(y.y(), y.strides().0, y.dimensions().0);
                    if n == 0 && f.number > 100 { wrong += 1 }
                    if warm { decoded.push(c.host_now().unwrap_or(0).saturating_sub(f.captured)) }
                } else { wrong += 1 }
            }
        }
    }
    c.send(&[wire::BYE]);
    for (what, ages) in [("captured to received", &mut whole), ("captured to decoded", &mut decoded)] {
        if ages.is_empty() { continue }
        ages.sort();
        let at = |p: f64| ages[(ages.len() as f64 * p) as usize] as f64 / 1000.0;
        println!("{what}: {} frames, middle {:.1} ms, 95% {:.1} ms, 99% {:.1} ms", ages.len(), at(0.5), at(0.95), at(0.99));
    }
    println!("{:.1} Mbit/s of picture, {wrong} frames without the test picture's number, {:?}", bytes as f64 * 8e-6 / seconds, c.numbers);
}
