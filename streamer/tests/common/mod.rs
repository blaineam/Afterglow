#![allow(dead_code)]
use afterglow_streamer::{client::Client, crypto::{Hello, Keys}, host::Host, input::Sink, pair::Store, source::{Open, Out, Source, Video, Want}, wire::{Event, Pad}};
use std::collections::BTreeMap;
use std::net::{SocketAddr, UdpSocket};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::Relaxed};
use std::sync::{mpsc::{channel, RecvTimeoutError, Sender}, Arc, Mutex};
use std::time::{Duration, Instant};

#[derive(Clone, Default)]
pub struct Recorder(pub Arc<Mutex<(Vec<Event>, Vec<Pad>)>>);
impl Sink for Recorder {
    fn event(&mut self, e: Event) { self.0.lock().unwrap().0.push(e) }
    fn pad(&mut self, p: &Pad) { self.0.lock().unwrap().1.push(*p) }
    fn has_pads(&self) -> bool { true }
}

/// Frames of made-up bytes at the asked rate: the network without an encoder.
pub struct Bytes(Arc<(AtomicBool, AtomicBool, AtomicU64)>);
impl Source for Bytes {
    fn key(&self) { self.0.1.store(true, Relaxed) }
    fn bitrate(&self, kbps: u32) { self.0.2.store(kbps as u64, Relaxed) }
}
impl Drop for Bytes {
    fn drop(&mut self) { self.0.0.store(true, Relaxed) }
}

pub fn content(captured: u64, len: usize) -> Vec<u8> {
    let mut x = captured | 1;
    (0..len).map(|_| { x ^= x << 13; x ^= x >> 7; x ^= x << 17; x as u8 }).collect()
}

pub fn bytes(want: Want, to: Sender<Out>) -> Result<Box<dyn Source>, String> {
    let c = Arc::new((AtomicBool::new(false), AtomicBool::new(true), AtomicU64::new(want.kbps as u64)));
    let s = c.clone();
    std::thread::spawn(move || {
        let start = Instant::now();
        for n in 0u64.. {
            if let Some(d) = (start + Duration::from_micros(n * 1_000_000 / want.fps as u64)).checked_duration_since(Instant::now()) { std::thread::sleep(d) }
            if s.0.load(Relaxed) { return }
            let key = s.1.swap(false, Relaxed);
            let size = (s.2.load(Relaxed) * 125 / want.fps as u64) as usize * if key { 4 } else { 1 };
            let captured = afterglow_streamer::now_us();
            if to.send(Out::Video(Video { bytes: content(captured, size.max(50)), key, hevc: true, captured })).is_err() { return }
            if to.send(Out::Audio(vec![0; 4 * 48_000 / want.fps as usize])).is_err() { return }
        }
    });
    Ok(Box::new(Bytes(c)))
}

pub fn start(store: Store, open: Open, sink: Box<dyn Sink>) -> (Arc<Host>, SocketAddr) {
    let host = Host::new("127.0.0.1:0".parse().unwrap(), "Test PC", store, open, sink).unwrap();
    let address = SocketAddr::new("127.0.0.1".parse().unwrap(), host.port());
    let h = host.clone();
    std::thread::spawn(move || h.run());
    (host, address)
}

pub fn ask(kbps: u32) -> Hello {
    Hello { time: 0, width: 1280, height: 720, fps: 60, hevc: true, max_kbps: kbps, name: "Test phone".into() }
}

pub fn paired(open: Open, sink: Box<dyn Sink>) -> (Arc<Host>, SocketAddr, Keys, [u8; 32]) {
    let phone = Keys::new();
    let mut store = Store::memory();
    let public = store.keys.public;
    store.allow(phone.public, "Test phone").unwrap();
    let (host, address) = start(store, open, sink);
    (host, address, phone, public)
}

/// A bad network between a player and `to`: delay with jitter, loss (single and in bursts) and a
/// bottleneck with a queue, each way.
#[derive(Clone, Copy, Default)]
pub struct Path { pub delay_ms: f64, pub jitter_ms: f64, pub loss: f64, pub burst: f64, pub mbps: f64 }

pub fn network(to: SocketAddr, path: Path) -> SocketAddr {
    let front = UdpSocket::bind("127.0.0.1:0").unwrap();
    let back = UdpSocket::bind("127.0.0.1:0").unwrap();
    for s in [&front, &back] { afterglow_streamer::host::larger_buffers(s) }
    let address = front.local_addr().unwrap();
    let player = Arc::new(Mutex::new(to));
    for up in [true, false] {
        let input = if up { &front } else { &back }.try_clone().unwrap();
        let output = if up { &back } else { &front }.try_clone().unwrap();
        let (tx, rx) = channel::<(Instant, Vec<u8>)>();
        let p = player.clone();
        std::thread::spawn(move || {
            let chance = || u32::from_le_bytes(afterglow_streamer::random()) as f64 / u32::MAX as f64;
            let (mut b, mut free, mut dropping) = ([0u8; 2048], Instant::now(), false);
            while let Ok((n, from)) = input.recv_from(&mut b) {
                if up { *p.lock().unwrap() = from }
                // In a burst most packets go; a burst lasts about five packets.
                dropping = if dropping { chance() > 0.2 } else { chance() < path.burst };
                if chance() < path.loss || dropping && chance() < 0.7 { continue }
                let now = Instant::now();
                let mut due = now;
                if path.mbps > 0.0 {
                    free = free.max(now) + Duration::from_secs_f64((n + 40) as f64 * 8.0 / path.mbps / 1e6);
                    if free - now > Duration::from_millis(150) { free -= Duration::from_secs_f64((n + 40) as f64 * 8.0 / path.mbps / 1e6); continue }
                    due = free;
                }
                due += Duration::from_secs_f64((path.delay_ms + chance() * path.jitter_ms) / 1000.0);
                let _ = tx.send((due, b[..n].to_vec()));
            }
        });
        let p = player.clone();
        std::thread::spawn(move || {
            // Kept in order of due time, so jitter reorders packets as a real path does.
            let mut queue: BTreeMap<(Instant, u64), Vec<u8>> = Default::default();
            let mut n = 0u64;
            loop {
                let wait = queue.keys().next().map(|k| k.0.saturating_duration_since(Instant::now())).unwrap_or(Duration::from_millis(50));
                if wait > Duration::from_micros(300) {
                    match rx.recv_timeout(wait - Duration::from_micros(200)) {
                        Ok((t, p)) => { n += 1; queue.insert((t, n), p); }
                        Err(RecvTimeoutError::Disconnected) => return,
                        _ => {}
                    }
                }
                while let Ok((t, p)) = rx.try_recv() { n += 1; queue.insert((t, n), p); }
                while let Some(e) = queue.first_entry() {
                    if e.key().0 > Instant::now() { break }
                    let to = if up { to } else { *p.lock().unwrap() };
                    let _ = output.send_to(&e.remove(), to);
                }
            }
        });
    }
    address
}

/// Watches for `seconds`; how old each frame was when it was whole, in µs, sorted.
pub fn watch(c: &mut Client, seconds: f64) -> Vec<u64> {
    let start = Instant::now();
    let mut ages = vec![];
    let mut said = Instant::now();
    while start.elapsed().as_secs_f64() < seconds && !c.over {
        if std::env::var("TRACE").is_ok() && said.elapsed().as_millis() > 500 { said = Instant::now(); println!("{:?}", c.numbers); }
        for f in c.poll() {
            assert!(f.bytes == content(f.captured, f.bytes.len()), "frame {} was damaged", f.number);
            if start.elapsed().as_secs_f64() > 1.0 { ages.push(c.host_now().unwrap_or(0).saturating_sub(f.captured)) }
        }
    }
    ages.sort();
    ages
}

pub fn ms(ages: &[u64], part: f64) -> f64 {
    ages.get((ages.len() as f64 * part) as usize).copied().unwrap_or(0) as f64 / 1000.0
}
