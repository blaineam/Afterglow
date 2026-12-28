//! A player without a screen: joins a host, puts frames together and measures. The phone's
//! player in `app/Packages/AfterglowStream` does the same in Swift.
use crate::assemble::{Assembler, Frame};
use crate::crypto::{self, Channel, Hello, Keys};
use crate::wire::{self, Feedback, Reader, Shard};
use crate::{now_us, random, unix_us};
use std::io;
use std::net::{SocketAddr, UdpSocket};
use std::time::Duration;

#[derive(Default, Debug, Clone)]
pub struct Numbers {
    pub packets: u64,
    pub lost_packets: u64,
    pub rebuilt: u64,
    pub asked_again: u64,
    pub lost_frames: u64,
    pub audio: u64,
    pub round_trip: u64,
    pub host_kbps: u32,
    pub bytes: u64,
}

pub struct Client {
    pub socket: UdpSocket,
    pub channel: Channel,
    pub host_name: String,
    host: SocketAddr,
    assembler: Assembler,
    highest: u64,
    /// Packet numbers `base..=mark` are being judged; later ones wait a turn, since packets
    /// overtake each other and one that is merely late is not lost.
    base: u64,
    mark: u64,
    counted: u64,
    later: u64,
    interval_bytes: u64,
    delays: Vec<i32>,
    zero: Option<u32>,
    least: (i32, i32, u64),
    /// The host's clock less ours, by the ping with the shortest round trip.
    offset: Option<(u64, i64)>,
    last_ping: u64,
    last_feedback: u64,
    newest: u32,
    pub numbers: Numbers,
    pub over: bool,
    pub seen_events: u32,
    pub rumble: Option<(u8, u16, u16)>,
    /// Whether games there see a real controller.
    pub pads: bool,
    /// The loudest sample heard, 0 to 32768.
    pub loudest: u16,
}

impl Client {
    pub fn join(keys: &Keys, host: &[u8; 32], addresses: &[SocketAddr], secret: Option<&[u8]>, hello: &Hello) -> io::Result<Client> {
        let socket = UdpSocket::bind(if addresses[0].is_ipv4() { "0.0.0.0:0" } else { "[::]:0" })?;
        crate::host::larger_buffers(&socket);
        socket.set_read_timeout(Some(Duration::from_millis(250)))?;
        let index = u32::from_le_bytes(random());
        let mut hello = hello.clone();
        hello.time = unix_us();
        let (packet, state) = crypto::hello(keys, host, secret, index, &hello);
        let mut state = Some(state);
        let mut b = [0u8; 2048];
        for _ in 0..12 {
            for a in addresses {
                let _ = socket.send_to(&packet, a);
            }
            let Ok((n, from)) = socket.recv_from(&mut b) else { continue };
            if b[0] != crypto::WELCOME || !addresses.contains(&from) { continue }
            if let Some((channel, host_name)) = crypto::finish(state.take().unwrap(), &b[..n], index) {
                let mut c = Client {
                    socket, channel, host_name, host: from, assembler: Assembler::new(), highest: 0, base: 1, mark: 0, counted: 0, later: 0, interval_bytes: 0,
                    delays: vec![], zero: None, least: (i32::MAX, i32::MAX, 0), offset: None, last_ping: 0, last_feedback: 0, newest: 0,
                    numbers: Default::default(), over: false, seen_events: 0, rumble: None, pads: false, loudest: 0,
                };
                c.socket.set_read_timeout(Some(Duration::from_millis(1)))?;
                c.ping();
                return Ok(c);
            }
            break;
        }
        Err(io::Error::new(io::ErrorKind::TimedOut, "no answer"))
    }

    pub fn send(&self, message: &[u8]) {
        let _ = self.socket.send_to(&self.channel.seal(message), self.host);
    }

    fn ping(&mut self) {
        self.last_ping = now_us();
        let mut b = vec![wire::PING];
        b.extend(self.last_ping.to_le_bytes());
        self.send(&b);
    }

    /// The host's clock, as now here.
    pub fn host_now(&self) -> Option<u64> {
        self.offset.map(|(_, o)| (now_us() as i64 + o) as u64)
    }

    /// Reads what has come; the frames ready to decode.
    pub fn poll(&mut self) -> Vec<Frame> {
        let mut b = [0u8; 2048];
        for _ in 0..64 {
            let Ok((n, _)) = self.socket.recv_from(&mut b) else { break };
            self.take(&b[..n]);
            if self.assembler.has_ready() {
                break;
            }
        }
        let now = now_us();
        if now - self.last_ping > if self.offset.is_none() { 20_000 } else { 200_000 } {
            self.ping();
        }
        let rtt = self.numbers.round_trip.max(1000);
        for m in self.assembler.missing(now, rtt) {
            self.numbers.asked_again += 1;
            self.send(&m.pack());
        }
        // Worth waiting about two round trips for a piece, never over a tenth of a second.
        let out = self.assembler.ready(now, (rtt * 2 + 15_000).min(100_000));
        if let Some(f) = out.last() {
            self.newest = f.number;
        }
        self.numbers.rebuilt = self.assembler.rebuilt;
        self.numbers.lost_frames = self.assembler.lost_frames;
        if now - self.last_feedback > 50_000 {
            self.feedback(now);
        }
        out
    }

    fn feedback(&mut self, now: u64) {
        let expected = (self.mark + 1).saturating_sub(self.base);
        // The least waited lately: what a queue that never empties adds, without the wait that a
        // frame's own packets cause each other.
        self.delays.sort();
        let least = self.delays.get(self.delays.len() / 10).copied();
        let queue = least.map(|m| m.wrapping_sub(self.least.0.min(self.least.1)).max(0) as u32).unwrap_or(0);
        let span = (now - self.last_feedback).max(1);
        self.numbers.lost_packets += expected.saturating_sub(self.counted);
        let f = Feedback {
            newest: self.newest, need_key: self.assembler.need_key, expected: expected.min(65535) as u16,
            received: self.counted.min(65535) as u16, queue_us: queue, kbps: (self.interval_bytes * 8_000 / span) as u32,
        };
        self.send(&f.pack());
        self.base = self.mark + 1;
        self.mark = self.highest;
        self.counted = std::mem::take(&mut self.later);
        self.interval_bytes = 0;
        self.delays.clear();
        self.last_feedback = now;
        if now - self.least.2 > 10_000_000 {
            self.least = (self.least.1, i32::MAX, now);
        }
    }

    fn take(&mut self, packet: &[u8]) {
        let Some((m, _)) = self.channel.open(packet) else { return };
        let n = u64::from_le_bytes(packet[5..13].try_into().unwrap());
        self.numbers.packets += 1;
        self.numbers.bytes += packet.len() as u64;
        self.interval_bytes += packet.len() as u64;
        self.highest = self.highest.max(n);
        if n > self.mark {
            self.later += 1;
        } else if n >= self.base {
            self.counted += 1;
        }
        let now = now_us();
        match m[0] {
            wire::VIDEO => {
                let Some((s, bytes)) = Shard::unpack(&m) else { return };
                // Against the first packet's, so that two unrelated clocks never meet the wrap.
                let raw = (now as u32).wrapping_sub(s.sent);
                let delay = raw.wrapping_sub(*self.zero.get_or_insert(raw)) as i32;
                self.least.1 = self.least.1.min(delay);
                if self.least.0 == i32::MAX { self.least.0 = delay }
                self.least.0 = self.least.0.min(delay);
                self.delays.push(delay);
                self.assembler.push(s, bytes, now);
            }
            wire::AUDIO => {
                self.numbers.audio += 1;
                let loudest = m[5.min(m.len())..].chunks_exact(2).map(|s| i16::from_le_bytes([s[0], s[1]]).unsigned_abs()).max();
                self.loudest = self.loudest.max(loudest.unwrap_or(0));
            }
            wire::PONG => {
                let mut r = Reader(&m[1..]);
                let (Some(sent), Some(there)) = (r.u64(), r.u64()) else { return };
                let rtt = now.saturating_sub(sent);
                self.numbers.round_trip = if self.numbers.round_trip == 0 { rtt } else { (self.numbers.round_trip * 7 + rtt) / 8 };
                if self.offset.is_none_or(|(best, _)| rtt <= best) {
                    self.offset = Some((rtt, there as i64 - (sent + rtt / 2) as i64));
                }
            }
            wire::STATUS => {
                let mut r = Reader(&m[1..]);
                self.pads = r.u8() == Some(1);
                self.numbers.host_kbps = r.u32().unwrap_or(0);
                self.assembler.sent_up_to(r.u32().unwrap_or(0));
            }
            wire::PATH => {
                let mut b = vec![wire::PATH_ANSWER];
                b.extend(&m[1..]);
                self.send(&b);
            }
            wire::EVENTS_SEEN => self.seen_events = Reader(&m[1..]).u32().unwrap_or(0),
            wire::RUMBLE => {
                let mut r = Reader(&m[1..]);
                if let (Some(p), Some(l), Some(h)) = (r.u8(), r.u16(), r.u16()) { self.rumble = Some((p, l, h)) }
            }
            wire::BYE => self.over = true,
            _ => {}
        }
    }
}
