//! The messages inside a session. Little-endian, one message to a packet.
pub const PACKET: usize = 1200; // fits every path, Tailscale's 1280-byte tunnel included
pub const SHARD_HEADER: usize = 29;
pub const SHARD: usize = PACKET - crate::crypto::HEADER - crate::crypto::TAG - SHARD_HEADER;

pub const VIDEO: u8 = 0x01;
pub const AUDIO: u8 = 0x02;
pub const STATUS: u8 = 0x03;
pub const PONG: u8 = 0x04;
pub const RUMBLE: u8 = 0x05;
pub const PATH: u8 = 0x06;
pub const BYE: u8 = 0x07;
pub const EVENTS_SEEN: u8 = 0x08;
pub const PING: u8 = 0x41;
pub const FEEDBACK: u8 = 0x42;
pub const PAD: u8 = 0x43;
pub const EVENTS: u8 = 0x44;
pub const PATH_ANSWER: u8 = 0x45;
pub const MISSING: u8 = 0x46;

pub struct Reader<'a>(pub &'a [u8]);

impl<'a> Reader<'a> {
    pub fn take(&mut self, n: usize) -> Option<&'a [u8]> {
        if self.0.len() < n {
            return None;
        }
        let (a, b) = self.0.split_at(n);
        self.0 = b;
        Some(a)
    }
    pub fn u8(&mut self) -> Option<u8> { Some(self.take(1)?[0]) }
    pub fn u16(&mut self) -> Option<u16> { Some(u16::from_le_bytes(self.take(2)?.try_into().unwrap())) }
    pub fn i16(&mut self) -> Option<i16> { Some(self.u16()? as i16) }
    pub fn u32(&mut self) -> Option<u32> { Some(u32::from_le_bytes(self.take(4)?.try_into().unwrap())) }
    pub fn u64(&mut self) -> Option<u64> { Some(u64::from_le_bytes(self.take(8)?.try_into().unwrap())) }
}

/// The start of a string, whole characters, in at most `max` bytes.
pub fn cut(s: &str, max: usize) -> &str {
    let mut n = s.len().min(max);
    while !s.is_char_boundary(n) {
        n -= 1;
    }
    &s[..n]
}

/// Another device's name, safe to print: no control characters.
pub fn clean(b: &[u8]) -> String {
    String::from_utf8_lossy(b).chars().filter(|c| !c.is_control()).take(64).collect()
}

/// One piece of one encoded frame.
#[derive(Clone, Debug, PartialEq)]
pub struct Shard {
    pub frame: u32,
    pub key: bool,
    pub hevc: bool,
    pub block: u8,
    pub blocks: u8,
    pub index: u8,
    pub data: u8,
    pub parity: u8,
    pub length: u32,
    pub captured: u64,
    pub sent: u32,
}

impl Shard {
    pub fn pack(&self, bytes: &[u8]) -> Vec<u8> {
        let mut b = Vec::with_capacity(SHARD_HEADER + bytes.len());
        b.push(VIDEO);
        b.extend(self.frame.to_le_bytes());
        b.push(self.key as u8 | (self.hevc as u8) << 1);
        b.extend([self.block, self.blocks, self.index, self.data, self.parity, 0, 0]);
        b.extend(self.length.to_le_bytes());
        b.extend(self.captured.to_le_bytes());
        b.extend(self.sent.to_le_bytes());
        b.extend(bytes);
        b
    }

    pub fn unpack(b: &[u8]) -> Option<(Shard, &[u8])> {
        let mut r = Reader(b);
        if r.u8()? != VIDEO {
            return None;
        }
        let frame = r.u32()?;
        let flags = r.u8()?;
        let (block, blocks, index, data, parity) = (r.u8()?, r.u8()?, r.u8()?, r.u8()?, r.u8()?);
        r.u16()?;
        let s = Shard { frame, key: flags & 1 != 0, hevc: flags & 2 != 0, block, blocks, index, data, parity, length: r.u32()?, captured: r.u64()?, sent: r.u32()? };
        let fits = s.blocks > 0 && s.block < s.blocks && s.data > 0 && (s.index as u16) < s.data as u16 + s.parity as u16
            && s.length > 0 && !r.0.is_empty() && r.0.len() <= SHARD && s.data as u16 + s.parity as u16 <= 255;
        fits.then_some((s, r.0))
    }
}

/// How the last moment went, from the player, for the bitrate.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Feedback {
    pub newest: u32,
    pub need_key: bool,
    pub expected: u16,
    pub received: u16,
    /// How long packets now wait in the network beyond the least they have waited, in µs.
    pub queue_us: u32,
    pub kbps: u32,
}

impl Feedback {
    pub fn pack(&self) -> Vec<u8> {
        let mut b = vec![FEEDBACK];
        b.extend(self.newest.to_le_bytes());
        b.push(self.need_key as u8);
        b.extend(self.expected.to_le_bytes());
        b.extend(self.received.to_le_bytes());
        b.extend(self.queue_us.to_le_bytes());
        b.extend(self.kbps.to_le_bytes());
        b
    }
    pub fn unpack(b: &[u8]) -> Option<Feedback> {
        let mut r = Reader(b.get(1..)?);
        Some(Feedback { newest: r.u32()?, need_key: r.u8()? & 1 != 0, expected: r.u16()?, received: r.u16()?, queue_us: r.u32()?, kbps: r.u32()? })
    }
}

/// A controller's whole state; the buttons are XInput's bits, with GUIDE at 0x400.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Pad {
    pub index: u8,
    pub sequence: u32,
    pub connected: bool,
    pub buttons: u16,
    pub triggers: [u8; 2],
    pub sticks: [i16; 4],
}

impl Pad {
    pub fn pack(&self) -> Vec<u8> {
        let mut b = vec![PAD, self.index];
        b.extend(self.sequence.to_le_bytes());
        b.push(self.connected as u8);
        b.extend(self.buttons.to_le_bytes());
        b.extend(self.triggers);
        for s in self.sticks {
            b.extend(s.to_le_bytes());
        }
        b
    }
    pub fn unpack(b: &[u8]) -> Option<Pad> {
        let mut r = Reader(b.get(1..)?);
        let p = Pad {
            index: r.u8()?, sequence: r.u32()?, connected: r.u8()? & 1 != 0, buttons: r.u16()?,
            triggers: [r.u8()?, r.u8()?], sticks: [r.i16()?, r.i16()?, r.i16()?, r.i16()?],
        };
        (p.index < 4).then_some(p)
    }
}

/// Asks for the shards of a block again; no shards means the whole frame was never seen.
#[derive(Clone, Debug, PartialEq)]
pub struct Missing {
    pub frame: u32,
    pub block: u8,
    pub shards: Vec<u8>,
}

impl Missing {
    pub fn pack(&self) -> Vec<u8> {
        let mut b = vec![MISSING];
        b.extend(self.frame.to_le_bytes());
        b.extend([self.block, self.shards.len() as u8]);
        b.extend(&self.shards);
        b
    }
    pub fn unpack(b: &[u8]) -> Option<Missing> {
        let mut r = Reader(b.get(1..)?);
        let (frame, block, n) = (r.u32()?, r.u8()?, r.u8()?);
        Some(Missing { frame, block, shards: r.take(n as usize)?.to_vec() })
    }
}

/// Keyboard and mouse, sent again until the host has seen them, in order.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Event {
    /// A USB HID keyboard usage.
    Key { usage: u16, down: bool },
    /// A place on the screen, 0 to 65535 each way.
    Move { x: u16, y: u16 },
    Nudge { dx: i16, dy: i16 },
    /// 0 left, 1 right, 2 middle.
    Button { button: u8, down: bool },
    /// In 120ths of a notch, up and right positive.
    Wheel { dx: i16, dy: i16 },
    Char(char),
}

pub fn pack_events(first: u32, events: &[Event]) -> Vec<u8> {
    let events = &events[..events.len().min(100)];
    let mut b = vec![EVENTS];
    b.extend(first.to_le_bytes());
    b.push(events.len() as u8);
    for e in events {
        let (kind, x, y) = match *e {
            Event::Key { usage, down } => (1u8, usage, down as u16),
            Event::Move { x, y } => (2, x, y),
            Event::Nudge { dx, dy } => (3, dx as u16, dy as u16),
            Event::Button { button, down } => (4, button as u16, down as u16),
            Event::Wheel { dx, dy } => (5, dx as u16, dy as u16),
            Event::Char(c) => (6, c as u32 as u16, (c as u32 >> 16) as u16),
        };
        b.push(kind);
        b.extend(x.to_le_bytes());
        b.extend(y.to_le_bytes());
    }
    b
}

pub fn unpack_events(b: &[u8]) -> Option<(u32, Vec<Event>)> {
    let mut r = Reader(b.get(1..)?);
    let first = r.u32()?;
    let count = r.u8()?;
    let mut out = Vec::with_capacity(count as usize);
    for _ in 0..count {
        let (kind, x, y) = (r.u8()?, r.u16()?, r.u16()?);
        out.push(match kind {
            1 => Event::Key { usage: x, down: y != 0 },
            2 => Event::Move { x, y },
            3 => Event::Nudge { dx: x as i16, dy: y as i16 },
            4 if x < 3 => Event::Button { button: x as u8, down: y != 0 },
            5 => Event::Wheel { dx: x as i16, dy: y as i16 },
            6 => Event::Char(char::from_u32(x as u32 | (y as u32) << 16).filter(|c| !c.is_control())?),
            _ => return None,
        });
    }
    Some((first, out))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn messages_survive_the_trip() {
        let s = Shard { frame: 9, key: true, hevc: false, block: 1, blocks: 2, index: 3, data: 4, parity: 1, length: 4000, captured: 77, sent: 88 };
        assert_eq!(Shard::unpack(&s.pack(b"abc")), Some((s, &b"abc"[..])));
        let f = Feedback { newest: 3, need_key: true, expected: 10, received: 9, queue_us: 5, kbps: 6 };
        assert_eq!(Feedback::unpack(&f.pack()), Some(f));
        let p = Pad { index: 1, sequence: 2, connected: true, buttons: 0x1234, triggers: [1, 255], sticks: [-32768, 32767, 0, -1] };
        assert_eq!(Pad::unpack(&p.pack()), Some(p));
        let e = [Event::Key { usage: 4, down: true }, Event::Move { x: 1, y: 65535 }, Event::Nudge { dx: -3, dy: 4 },
                 Event::Button { button: 2, down: false }, Event::Wheel { dx: 0, dy: -120 }, Event::Char('🎮')];
        assert_eq!(unpack_events(&pack_events(12, &e)), Some((12, e.to_vec())));
    }

    #[test]
    fn noise_never_panics() {
        for i in 0..200_000usize {
            let r = crate::random::<48>();
            let mut b = r[..i % 49].to_vec();
            if let Some(f) = b.first_mut() {
                *f = [VIDEO, FEEDBACK, PAD, EVENTS][i % 4];
            }
            let _ = (Shard::unpack(&b), Feedback::unpack(&b), Pad::unpack(&b), unpack_events(&b), crate::crypto::Hello::unpack(&b));
        }
    }
}
