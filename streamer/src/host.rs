//! The computer's side: lets paired phones in, sends them the screen, does what they press.
use crate::crypto::{self, Channel};
use crate::input::{Held, Sink};
use crate::pair::{addresses, Invitation, Store};
use crate::source::{Open, Out, Source, Want};
use crate::wire::{self, Feedback, Missing, Pad};
use crate::{assemble, now_us, random, rate::Rate};
use std::collections::{HashMap, VecDeque};
use std::io;
use std::net::{SocketAddr, UdpSocket};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering::Relaxed};
use std::sync::mpsc::{channel, Receiver, RecvTimeoutError};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

pub const PORT: u16 = 47811;
const QUIET: u64 = 2_000_000; // the picture pauses
const GONE: u64 = 10_000_000; // the session ends
const PAIRING: u64 = 5 * 60 * 1_000_000;

struct Session {
    channel: Channel,
    phone: [u8; 32],
    name: String,
    index: u32,
    want: Want,
    pairing: bool,
    address: Mutex<SocketAddr>,
    heard: AtomicU64,
    challenge: Mutex<Option<(SocketAddr, [u8; 8], u64)>>,
    rate: Mutex<Rate>,
    sent: Mutex<VecDeque<(u32, Vec<Vec<u8>>)>>,
    events_seen: AtomicU32,
    over: AtomicBool,
}

struct Pending {
    session: Arc<Session>,
    question: Vec<u8>,
    answer: Vec<u8>,
}

pub struct Host {
    socket: UdpSocket,
    name: String,
    store: Mutex<Store>,
    open: Open,
    input: Mutex<Held>,
    invitation: Mutex<Option<([u8; 16], u64)>>,
    pending: Mutex<Option<Pending>>,
    current: Mutex<Option<Arc<Session>>>,
    last_hello: Mutex<HashMap<[u8; 32], u64>>,
    allowance: Mutex<(f64, u64)>,
    source: Mutex<Option<Box<dyn Source>>>,
    stop: AtomicBool,
    pub quiet: bool,
    pub frames: AtomicU64,
    pub refused: AtomicU64,
}

impl Host {
    pub fn new(bind: SocketAddr, name: &str, store: Store, open: Open, sink: Box<dyn Sink>) -> io::Result<Arc<Host>> {
        let socket = UdpSocket::bind(bind)?;
        socket.set_read_timeout(Some(Duration::from_millis(5)))?;
        larger_buffers(&socket);
        Ok(Arc::new(Host {
            socket, name: name.into(), store: Mutex::new(store), open, input: Mutex::new(Held::new(sink)),
            invitation: Mutex::new(None), pending: Mutex::new(None), current: Mutex::new(None),
            last_hello: Default::default(), allowance: Mutex::new((20.0, now_us())), source: Mutex::new(None),
            stop: AtomicBool::new(false), quiet: false, frames: AtomicU64::new(0), refused: AtomicU64::new(0),
        }))
    }

    pub fn port(&self) -> u16 {
        self.socket.local_addr().map(|a| a.port()).unwrap_or(PORT)
    }

    /// A new code, good for five minutes and one phone.
    pub fn invite(&self) -> Invitation {
        let secret = random();
        *self.invitation.lock().unwrap() = Some((secret, now_us() + PAIRING));
        Invitation { host: self.store.lock().unwrap().keys.public, secret, addresses: addresses(self.port()) }
    }

    pub fn phones(&self) -> usize {
        self.store.lock().unwrap().phones.len()
    }

    pub fn stop(&self) {
        self.stop.store(true, Relaxed);
    }

    fn say(&self, text: String) {
        if !self.quiet {
            crate::say(&text);
        }
    }

    /// Runs until `stop`.
    pub fn run(self: &Arc<Host>) {
        let mut packet = [0u8; 2048];
        let mut tick = Instant::now();
        while !self.stop.load(Relaxed) {
            if let Ok((n, from)) = self.socket.recv_from(&mut packet) {
                self.heard(&packet[..n], from);
            }
            if tick.elapsed() > Duration::from_millis(50) {
                tick = Instant::now();
                self.tick();
            }
        }
        self.end(None);
    }

    fn heard(self: &Arc<Host>, packet: &[u8], from: SocketAddr) {
        match packet.first() {
            Some(&crypto::DATA) => self.message(packet, from),
            Some(&(crypto::HELLO | crypto::PAIR)) if self.greet(packet, from).is_none() => {
                self.refused.fetch_add(1, Relaxed);
            }
            _ => {}
        }
    }

    /// Twenty at once, then twenty a second: a key agreement costs far more than a packet.
    fn may_greet(&self) -> bool {
        let mut a = self.allowance.lock().unwrap();
        let now = now_us();
        a.0 = (a.0 + (now - a.1) as f64 / 50_000.0).min(20.0);
        a.1 = now;
        if a.0 < 1.0 {
            return false;
        }
        a.0 -= 1.0;
        true
    }

    fn greet(self: &Arc<Host>, packet: &[u8], from: SocketAddr) -> Option<()> {
        // The same question again, because the answer was lost: the same answer.
        if let Some(p) = self.pending.lock().unwrap().as_ref() {
            if p.question == packet {
                let _ = self.socket.send_to(&p.answer, from);
                return Some(());
            }
        }
        let keys = self.store.lock().unwrap().keys.clone();
        if packet.len() < 21 || !crypto::same(&crypto::stamp(&keys.public, &packet[..packet.len() - 16]), &packet[packet.len() - 16..]) || !self.may_greet() {
            return None;
        }
        let pairing = packet[0] == crypto::PAIR;
        let secret = if pairing {
            let i = *self.invitation.lock().unwrap();
            Some(i.filter(|(_, until)| *until > now_us())?.0)
        } else {
            None
        };
        let asking = crypto::read_hello(&keys, secret.as_ref().map(|s| &s[..]), packet)?;
        if !pairing && !self.store.lock().unwrap().knows(&asking.client) {
            return None;
        }
        {
            // A recorded question cannot be asked again.
            let mut last = self.last_hello.lock().unwrap();
            let t = last.entry(asking.client).or_insert(0);
            if asking.hello.time <= *t {
                return None;
            }
            *t = asking.hello.time;
        }
        let (phone, hello) = (asking.client, asking.hello.clone());
        let index = u32::from_le_bytes(random()) | 1;
        let (answer, channel) = asking.answer(index, &self.name)?;
        let _ = self.socket.send_to(&answer, from);
        let session = Arc::new(Session {
            channel, phone, index, pairing,
            want: Want { width: hello.width as u32, height: hello.height as u32, fps: hello.fps as u32, hevc: hello.hevc, kbps: Rate::new(hello.max_kbps).picture() },
            name: hello.name, address: Mutex::new(from), heard: AtomicU64::new(now_us()), challenge: Mutex::new(None),
            rate: Mutex::new(Rate::new(hello.max_kbps)), sent: Default::default(), events_seen: AtomicU32::new(0), over: AtomicBool::new(false),
        });
        *self.pending.lock().unwrap() = Some(Pending { session, question: packet.to_vec(), answer });
        Some(())
    }

    fn message(self: &Arc<Host>, packet: &[u8], from: SocketAddr) {
        if packet.len() < crypto::HEADER {
            return;
        }
        let index = u32::from_le_bytes(packet[1..5].try_into().unwrap());
        let current = self.current.lock().unwrap().clone().filter(|s| s.index == index);
        if let Some(s) = current {
            if let Some((m, newest)) = s.channel.open(packet) {
                self.act(&s, &m, newest, from);
            }
            return;
        }
        // The first packet under a new key proves the phone holds it: only now does a new
        // session replace the old one, and only now is a new phone remembered.
        let waiting = self.pending.lock().unwrap().as_ref().map(|p| p.session.clone()).filter(|s| s.index == index);
        let Some(s) = waiting else { return };
        let Some((m, newest)) = s.channel.open(packet) else { return };
        *self.pending.lock().unwrap() = None;
        if s.pairing {
            if self.invitation.lock().unwrap().take().is_none() {
                return; // another phone used the code first
            }
            if let Err(e) = self.store.lock().unwrap().allow(s.phone, &s.name) {
                self.say(format!("Couldn't remember this phone: {e}"));
            }
            self.say(format!("Paired with {}.", s.name));
        }
        // Where this packet came from, not where the question did: that one could have been copied.
        *s.address.lock().unwrap() = from;
        self.end(None);
        *self.current.lock().unwrap() = Some(s.clone());
        self.say(format!("{} is watching from {from}.", s.name));
        self.show(&s);
        self.act(&s, &m, newest, from);
    }

    fn send(&self, s: &Session, message: &[u8]) {
        let to = *s.address.lock().unwrap();
        let _ = self.socket.send_to(&s.channel.seal(message), to);
    }

    fn act(&self, s: &Arc<Session>, m: &[u8], newest: bool, from: SocketAddr) {
        let now = now_us();
        s.heard.store(now, Relaxed);
        let kind = m.first().copied().unwrap_or(0);
        if newest && *s.address.lock().unwrap() != from {
            self.moved(s, kind, m, from, now);
        }
        match kind {
            wire::PING if m.len() == 9 => {
                let mut b = vec![wire::PONG];
                b.extend(&m[1..]);
                b.extend(now.to_le_bytes());
                self.send(s, &b);
            }
            wire::FEEDBACK => {
                let Some(f) = Feedback::unpack(m) else { return };
                if let Some(kbps) = s.rate.lock().unwrap().heard(&f, now) {
                    if let Some(o) = self.source.lock().unwrap().as_ref() {
                        o.bitrate(kbps);
                    }
                }
                if f.need_key {
                    if let Some(o) = self.source.lock().unwrap().as_ref() {
                        o.key();
                    }
                }
            }
            wire::MISSING => {
                let Some(want) = Missing::unpack(m) else { return };
                self.again(s, &want);
            }
            wire::PAD => {
                if let Some(p) = Pad::unpack(m) {
                    self.input.lock().unwrap().pad(p, now);
                }
            }
            wire::EVENTS => {
                let Some((first, events)) = wire::unpack_events(m) else { return };
                let mut input = self.input.lock().unwrap();
                let seen = s.events_seen.load(Relaxed);
                // Each event once and in order: skip those already done, stop at a gap.
                let skip = seen.wrapping_sub(first);
                if first.wrapping_sub(seen) as i32 <= 0 && (skip as usize) < events.len() {
                    for e in &events[skip as usize..] {
                        input.event(*e);
                    }
                    s.events_seen.store(first.wrapping_add(events.len() as u32), Relaxed);
                }
                drop(input);
                let mut b = vec![wire::EVENTS_SEEN];
                b.extend(s.events_seen.load(Relaxed).to_le_bytes());
                self.send(s, &b);
            }
            wire::BYE => {
                self.end(Some(s));
            }
            _ => {}
        }
    }

    /// The phone's address changed (Wi-Fi to cellular). The picture follows only once the new
    /// address has answered a question, or a copied packet could aim the stream at someone else.
    fn moved(&self, s: &Session, kind: u8, m: &[u8], from: SocketAddr, now: u64) {
        let mut c = s.challenge.lock().unwrap();
        if kind == wire::PATH_ANSWER {
            if let Some((address, token, _)) = *c {
                if address == from && crypto::same(&token, &m[1..]) {
                    *s.address.lock().unwrap() = from;
                    *c = None;
                }
            }
            return;
        }
        if c.is_none_or(|(a, _, at)| a != from || now - at > 100_000) {
            let token = random::<8>();
            *c = Some((from, token, now));
            let mut b = vec![wire::PATH];
            b.extend(token);
            let _ = self.socket.send_to(&s.channel.seal(&b), from);
        }
    }

    fn again(&self, s: &Session, want: &Missing) {
        let packets: Vec<Vec<u8>> = {
            let sent = s.sent.lock().unwrap();
            let Some((_, all)) = sent.iter().find(|(n, _)| *n == want.frame) else { return };
            all.iter()
                .filter(|p| want.shards.is_empty() && (want.block == 0 || p[6] == want.block) || p[6] == want.block && want.shards.contains(&p[8]))
                .take(150).cloned().collect()
        };
        for mut p in packets {
            assemble::stamp_sent(&mut p, now_us());
            self.send(s, &p);
        }
    }

    fn tick(&self) {
        let now = now_us();
        let Some(s) = self.current.lock().unwrap().clone() else { return };
        let silent = now.saturating_sub(s.heard.load(Relaxed));
        if silent > GONE || s.over.load(Relaxed) {
            self.end(Some(&s));
            return;
        }
        let mut input = self.input.lock().unwrap();
        input.rest(now);
        if silent > 1_000_000 {
            input.release();
        }
        let rumble = input.sink.rumble();
        let pads = input.sink.has_pads();
        drop(input);
        if let Some((pad, low, high)) = rumble {
            let mut b = vec![wire::RUMBLE, pad];
            b.extend(low.to_le_bytes());
            b.extend(high.to_le_bytes());
            self.send(&s, &b);
        }
        // Said again every time: it is small, and nothing else repeats it.
        let mut b = vec![wire::STATUS, pads as u8];
        b.extend(s.rate.lock().unwrap().kbps.to_le_bytes());
        // The newest frame's number: a still screen sends no later one to show that it was lost.
        b.extend(s.sent.lock().unwrap().back().map_or(0, |f| f.0 + 1).to_le_bytes());
        self.send(&s, &b);
    }

    fn end(&self, only: Option<&Arc<Session>>) {
        let mut current = self.current.lock().unwrap();
        let Some(s) = current.clone().filter(|s| only.is_none_or(|o| Arc::ptr_eq(o, s))) else { return };
        *current = None;
        drop(current);
        s.over.store(true, Relaxed);
        self.send(&s, &[wire::BYE]);
        *self.source.lock().unwrap() = None;
        self.input.lock().unwrap().release();
        self.say(format!("{} has stopped watching.", s.name));
    }

    fn show(self: &Arc<Host>, s: &Arc<Session>) {
        let (to, from) = channel();
        match (self.open)(s.want, to) {
            Ok(source) => *self.source.lock().unwrap() = Some(source),
            Err(e) => {
                self.say(format!("Can't show the screen: {e}"));
                s.over.store(true, Relaxed);
                return;
            }
        }
        let (host, s) = (self.clone(), s.clone());
        std::thread::spawn(move || host.pump(&s, from));
    }

    /// Sends what the source makes until the session is over.
    fn pump(&self, s: &Session, from: Receiver<Out>) {
        let mut number = 0u32;
        let mut sound = 0u32;
        let mut rest: Vec<u8> = vec![];
        while !s.over.load(Relaxed) {
            let out = match from.recv_timeout(Duration::from_millis(200)) {
                Ok(o) => o,
                Err(RecvTimeoutError::Timeout) => continue,
                Err(RecvTimeoutError::Disconnected) => break,
            };
            if now_us().saturating_sub(s.heard.load(Relaxed)) > QUIET {
                continue;
            }
            match out {
                Out::Video(v) => {
                    let (parity, kbps) = { let r = s.rate.lock().unwrap(); (r.parity(), r.kbps) };
                    let mut packets = assemble::split(number, v.key, v.hevc, v.captured, &v.bytes, parity);
                    self.pace(s, &mut packets, kbps);
                    let mut sent = s.sent.lock().unwrap();
                    sent.push_back((number, packets));
                    if sent.len() > 48 {
                        sent.pop_front();
                    }
                    number += 1;
                    self.frames.fetch_add(1, Relaxed);
                }
                Out::Audio(pcm) => {
                    // Five milliseconds to a packet: 240 samples, two sides, two bytes.
                    rest.extend(pcm);
                    let whole = rest.len() / 960 * 960;
                    for piece in rest[..whole].chunks(960) {
                        let mut b = vec![wire::AUDIO];
                        b.extend(sound.to_le_bytes());
                        b.extend(piece);
                        self.send(s, &b);
                        sound = sound.wrapping_add(1);
                    }
                    rest.drain(..whole);
                }
                Out::Failed(e) => {
                    self.say(format!("The screen stopped: {e}"));
                    break;
                }
            }
        }
        s.over.store(true, Relaxed);
    }

    /// A frame's packets a few at a time, at about six times the bitrate, so that a router's
    /// small buffer is not hit by a whole key frame at once.
    fn pace(&self, s: &Session, packets: &mut [Vec<u8>], kbps: u32) {
        let start = Instant::now();
        let mut bytes = 0u64;
        let rate = (kbps as u64 * 6).max(100_000);
        for burst in packets.chunks_mut(8) {
            let due = Duration::from_micros(bytes * 8_000 / rate);
            while start.elapsed() < due {
                let left = due - start.elapsed().min(due);
                if left > Duration::from_millis(2) { std::thread::sleep(Duration::from_millis(1)) } else { std::thread::yield_now() }
            }
            for p in burst {
                assemble::stamp_sent(p, now_us());
                self.send(s, p);
                bytes += p.len() as u64;
            }
        }
    }
}

/// Room for a burst; the system's own limit applies.
pub fn larger_buffers(socket: &UdpSocket) {
    #[cfg(unix)]
    {
        use std::os::fd::AsRawFd;
        let n: i32 = 4 << 20;
        for option in [sys::SO_SNDBUF, sys::SO_RCVBUF] {
            unsafe { sys::setsockopt(socket.as_raw_fd(), sys::SOL_SOCKET, option, &n as *const i32 as *const _, 4) };
        }
    }
    #[cfg(windows)]
    {
        use std::os::windows::io::AsRawSocket;
        let n: i32 = 4 << 20;
        for option in [0x1001, 0x1002] {
            unsafe { sys::setsockopt(socket.as_raw_socket() as usize, 0xffff, option, &n as *const i32 as *const _, 4) };
        }
    }
}

#[cfg(unix)]
mod sys {
    #[cfg(target_os = "macos")]
    pub const VALUES: (i32, i32, i32) = (0xffff, 0x1001, 0x1002);
    #[cfg(not(target_os = "macos"))]
    pub const VALUES: (i32, i32, i32) = (1, 7, 8);
    pub const SOL_SOCKET: i32 = VALUES.0;
    pub const SO_SNDBUF: i32 = VALUES.1;
    pub const SO_RCVBUF: i32 = VALUES.2;
    extern "C" {
        pub fn setsockopt(s: i32, level: i32, name: i32, value: *const std::ffi::c_void, length: u32) -> i32;
    }
}

#[cfg(windows)]
mod sys {
    #[link(name = "ws2_32")]
    extern "system" {
        pub fn setsockopt(s: usize, level: i32, name: i32, value: *const std::ffi::c_void, length: i32) -> i32;
    }
}
