//! Who may connect, and the encryption of everything after that. Noise (noiseprotocol.org):
//! `IK` for a phone that is already paired, `IKpsk1` for pairing, where the one-time secret from
//! the code on the computer's screen is the pre-shared key. The host says nothing at all to a
//! packet that does not prove it knows the host's public key, and nothing to an unknown phone.
use crate::wire;
use sha2::{Digest, Sha256};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;

pub const HELLO: u8 = 1;
pub const PAIR: u8 = 2;
pub const WELCOME: u8 = 3;
pub const DATA: u8 = 4;
pub const PROLOGUE: &[u8] = b"afterglow-stream-1";
pub const HEADER: usize = 13;
pub const TAG: usize = 16;
/// The payloads have a fixed size, so the answer is never larger than the question.
pub const HELLO_PAYLOAD: usize = 128;
pub const WELCOME_PAYLOAD: usize = 64;

const IK: &str = "Noise_IK_25519_ChaChaPoly_SHA256";
const IK_PSK: &str = "Noise_IKpsk1_25519_ChaChaPoly_SHA256";

#[derive(Clone)]
pub struct Keys {
    pub private: [u8; 32],
    pub public: [u8; 32],
}

impl Keys {
    pub fn new() -> Keys {
        let pair = snow::Builder::new(IK.parse().unwrap()).generate_keypair().expect("random numbers");
        Keys { private: pair.private.try_into().unwrap(), public: pair.public.try_into().unwrap() }
    }
}

impl Default for Keys {
    fn default() -> Self {
        Keys::new()
    }
}

/// The pre-shared key made from a pairing secret.
pub fn pairing_key(secret: &[u8]) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(b"afterglow-pair-1");
    h.update(secret);
    h.finalize().into()
}

/// HMAC-SHA256.
pub fn hmac(key: &[u8; 32], data: &[u8]) -> [u8; 32] {
    let pad = |x: u8| -> [u8; 64] {
        let mut p = [x; 64];
        for (a, b) in p.iter_mut().zip(key) {
            *a ^= b;
        }
        p
    };
    let inner = Sha256::new().chain_update(pad(0x36)).chain_update(data).finalize();
    Sha256::new().chain_update(pad(0x5c)).chain_update(inner).finalize().into()
}

/// A cheap check that the sender knows this host's public key, before any key agreement is done.
pub fn stamp(host_public: &[u8; 32], packet: &[u8]) -> [u8; 16] {
    let key: [u8; 32] = Sha256::new().chain_update(b"afterglow-stamp-1").chain_update(host_public).finalize().into();
    hmac(&key, packet)[..16].try_into().unwrap()
}

pub fn same(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0u8, |d, (x, y)| d | (x ^ y)) == 0
}

/// A session's two keys and packet counters.
pub struct Channel {
    state: snow::StatelessTransportState,
    pub remote_index: u32,
    counter: AtomicU64,
    window: Mutex<Window>,
}

impl Channel {
    pub fn new(state: snow::StatelessTransportState, remote_index: u32) -> Channel {
        Channel { state, remote_index, counter: AtomicU64::new(0), window: Mutex::new(Window::default()) }
    }

    pub fn seal(&self, message: &[u8]) -> Vec<u8> {
        let n = self.counter.fetch_add(1, Ordering::Relaxed);
        let mut out = vec![0u8; HEADER + message.len() + TAG];
        out[0] = DATA;
        out[1..5].copy_from_slice(&self.remote_index.to_le_bytes());
        out[5..13].copy_from_slice(&n.to_le_bytes());
        let len = self.state.write_message(n, message, &mut out[HEADER..]).expect("a message that fits");
        out.truncate(HEADER + len);
        out
    }

    /// The message in a packet, with whether it is the newest so far; nil for a forged, damaged
    /// or repeated one.
    pub fn open(&self, packet: &[u8]) -> Option<(Vec<u8>, bool)> {
        if packet.len() < HEADER + TAG || packet[0] != DATA {
            return None;
        }
        let n = u64::from_le_bytes(packet[5..13].try_into().unwrap());
        if n >= u64::MAX - 1 || !self.window.lock().unwrap().is_new(n) {
            return None;
        }
        let mut out = vec![0u8; packet.len() - HEADER];
        let len = self.state.read_message(n, &packet[HEADER..], &mut out).ok()?;
        out.truncate(len);
        // Marked only once it is proved genuine, and checked again: another thread may have had it.
        self.window.lock().unwrap().accept(n).map(|newest| (out, newest))
    }
}

/// The last 2048 packet numbers seen, so that a recorded packet cannot be played again.
#[derive(Default)]
pub struct Window {
    next: u64,
    bits: [u64; 32],
}

impl Window {
    const SIZE: u64 = 2048;

    pub fn is_new(&self, n: u64) -> bool {
        if n >= self.next {
            return true;
        }
        if self.next - n > Self::SIZE {
            return false;
        }
        self.bits[(n / 64 % 32) as usize] & (1 << (n % 64)) == 0
    }

    pub fn accept(&mut self, n: u64) -> Option<bool> {
        if !self.is_new(n) {
            return None;
        }
        let newest = n >= self.next;
        if newest {
            for i in self.next.max(n.saturating_sub(Self::SIZE - 1))..=n {
                self.bits[(i / 64 % 32) as usize] &= !(1 << (i % 64));
            }
            self.next = n + 1;
        }
        self.bits[(n / 64 % 32) as usize] |= 1 << (n % 64);
        Some(newest)
    }
}

/// What a phone asks for when it connects.
#[derive(Clone, Debug, PartialEq)]
pub struct Hello {
    pub time: u64,
    pub width: u16,
    pub height: u16,
    pub fps: u8,
    pub hevc: bool,
    pub max_kbps: u32,
    pub name: String,
}

impl Hello {
    pub fn pack(&self) -> Vec<u8> {
        let mut b = vec![1u8];
        b.extend(self.time.to_le_bytes());
        b.extend(self.width.to_le_bytes());
        b.extend(self.height.to_le_bytes());
        b.push(self.fps);
        b.push(self.hevc as u8);
        b.extend(self.max_kbps.to_le_bytes());
        let name = wire::cut(&self.name, 64);
        b.push(name.len() as u8);
        b.extend(name.as_bytes());
        b.resize(HELLO_PAYLOAD, 0);
        b
    }

    pub fn unpack(b: &[u8]) -> Option<Hello> {
        let mut r = wire::Reader(b);
        if r.u8()? != 1 {
            return None;
        }
        Some(Hello {
            time: r.u64()?,
            width: r.u16()?.clamp(320, 7680),
            height: r.u16()?.clamp(240, 4320),
            fps: r.u8()?.clamp(10, 240),
            hevc: r.u8()? & 1 != 0,
            max_kbps: r.u32()?.clamp(500, 300_000),
            name: { let n = r.u8()? as usize; wire::clean(r.take(n)?) },
        })
    }
}

/// The phone's first packet, and the state that reads the answer.
pub fn hello(keys: &Keys, host: &[u8; 32], secret: Option<&[u8]>, index: u32, hello: &Hello) -> (Vec<u8>, snow::HandshakeState) {
    let psk = secret.map(pairing_key);
    let mut builder = snow::Builder::new(if psk.is_some() { IK_PSK } else { IK }.parse().unwrap())
        .prologue(PROLOGUE).unwrap()
        .local_private_key(&keys.private).unwrap()
        .remote_public_key(host).unwrap();
    if let Some(psk) = &psk {
        builder = builder.psk(1, psk).unwrap();
    }
    let mut state = builder.build_initiator().unwrap();
    let mut packet = vec![0u8; 512];
    packet[0] = if psk.is_some() { PAIR } else { HELLO };
    packet[1..5].copy_from_slice(&index.to_le_bytes());
    let len = state.write_message(&hello.pack(), &mut packet[5..]).unwrap();
    packet.truncate(5 + len);
    let mark = stamp(host, &packet);
    packet.extend(mark);
    (packet, state)
}

/// Reads the host's answer: the channel, this phone's index in it and the host's name.
pub fn finish(mut state: snow::HandshakeState, packet: &[u8], index: u32) -> Option<(Channel, String)> {
    if packet.len() < 9 || packet[0] != WELCOME || packet[5..9] != index.to_le_bytes() {
        return None;
    }
    let mut payload = [0u8; 256];
    let len = state.read_message(&packet[9..], &mut payload).ok()?;
    let mut r = wire::Reader(&payload[..len]);
    if r.u8()? != 1 {
        return None;
    }
    let n = r.u8()? as usize;
    let name = wire::clean(r.take(n)?);
    let remote = u32::from_le_bytes(packet[1..5].try_into().unwrap());
    Some((Channel::new(state.into_stateless_transport_mode().ok()?, remote), name))
}

/// A phone's first packet as the host reads it.
pub struct Asking {
    state: snow::HandshakeState,
    pub client: [u8; 32],
    pub client_index: u32,
    pub hello: Hello,
}

pub fn read_hello(keys: &Keys, secret: Option<&[u8]>, packet: &[u8]) -> Option<Asking> {
    if packet.len() < 5 + 16 || packet.len() > 512 {
        return None;
    }
    let (body, mark) = packet.split_at(packet.len() - 16);
    if !same(&stamp(&keys.public, body), mark) {
        return None;
    }
    let psk = secret.map(pairing_key);
    let mut builder = snow::Builder::new(if psk.is_some() { IK_PSK } else { IK }.parse().unwrap())
        .prologue(PROLOGUE).ok()?
        .local_private_key(&keys.private).ok()?;
    if let Some(psk) = &psk {
        builder = builder.psk(1, psk).ok()?;
    }
    let mut state = builder.build_responder().ok()?;
    let mut payload = [0u8; 512];
    let len = state.read_message(&body[5..], &mut payload).ok()?;
    if len != HELLO_PAYLOAD {
        return None;
    }
    Some(Asking {
        client: state.get_remote_static()?.try_into().ok()?,
        client_index: u32::from_le_bytes(packet[1..5].try_into().unwrap()),
        hello: Hello::unpack(&payload[..len])?,
        state,
    })
}

impl Asking {
    pub fn answer(mut self, index: u32, host_name: &str) -> Option<(Vec<u8>, Channel)> {
        let name = wire::cut(host_name, 60);
        let mut payload = vec![1u8, name.len() as u8];
        payload.extend(name.as_bytes());
        payload.resize(WELCOME_PAYLOAD, 0);
        let mut packet = vec![0u8; 256];
        packet[0] = WELCOME;
        packet[1..5].copy_from_slice(&index.to_le_bytes());
        packet[5..9].copy_from_slice(&self.client_index.to_le_bytes());
        let len = self.state.write_message(&payload, &mut packet[9..]).ok()?;
        packet.truncate(9 + len);
        Some((packet, Channel::new(self.state.into_stateless_transport_mode().ok()?, self.client_index)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ask() -> Hello {
        Hello { time: 5, width: 1920, height: 1080, fps: 60, hevc: true, max_kbps: 40_000, name: "Phone \u{1b}[31m".into() }
    }

    fn joined(secret: Option<&[u8]>) -> (Channel, Channel) {
        let (host, phone) = (Keys::new(), Keys::new());
        let (packet, state) = hello(&phone, &host.public, secret, 7, &ask());
        let asking = read_hello(&host, secret, &packet).unwrap();
        assert_eq!(asking.client, phone.public);
        assert_eq!(asking.hello.name, "Phone [31m");
        let (answer, h) = asking.answer(9, "PC").unwrap();
        assert!(answer.len() <= packet.len(), "the answer must not amplify");
        let (c, name) = finish(state, &answer, 7).unwrap();
        assert_eq!(name, "PC");
        (h, c)
    }

    #[test]
    fn both_ways() {
        for secret in [None, Some(&b"0123456789abcdef"[..])] {
            let (h, c) = joined(secret);
            assert_eq!(c.open(&h.seal(b"frame")).unwrap().0, b"frame");
            assert_eq!(h.open(&c.seal(b"pad")).unwrap().0, b"pad");
        }
    }

    #[test]
    fn a_wrong_secret_or_host_key_gets_nothing() {
        let (host, phone) = (Keys::new(), Keys::new());
        let (packet, _) = hello(&phone, &host.public, Some(b"right right righ"), 1, &ask());
        assert!(read_hello(&host, Some(b"wrong wrong wron"), &packet).is_none());
        assert!(read_hello(&host, None, &packet).is_none());
        assert!(read_hello(&Keys::new(), Some(b"right right righ"), &packet).is_none());
        for i in 0..packet.len() {
            let mut p = packet.clone();
            p[i] ^= 1;
            assert!(read_hello(&host, Some(b"right right righ"), &p).is_none(), "byte {i}");
        }
    }

    #[test]
    fn repeats_and_changes_are_refused() {
        let (h, c) = joined(None);
        let p = h.seal(b"one");
        assert!(c.open(&p).is_some());
        assert!(c.open(&p).is_none());
        assert!(h.open(&h.seal(b"reflected")).is_none());
        let good = h.seal(b"two");
        for i in 5..good.len() {
            let mut p = good.clone();
            p[i] ^= 0x80;
            assert!(c.open(&p).is_none(), "byte {i}");
        }
        assert!(c.open(&good).is_some());
    }

    #[test]
    fn window_takes_late_packets_once() {
        let mut w = Window::default();
        assert_eq!(w.accept(0), Some(true));
        assert_eq!(w.accept(5000), Some(true));
        assert_eq!(w.accept(4000), Some(false));
        assert_eq!(w.accept(4000), None);
        assert_eq!(w.accept(5000 - 2048), None);
        assert_eq!(w.accept(5000 - 2047), Some(false));
        for n in 5001..12000 {
            assert!(w.is_new(n));
            w.accept(n);
            assert!(!w.is_new(n));
        }
    }
}
