//! Frames into packets and back. A frame is split into blocks of at most 100 data shards, each
//! with its own parity; the player asks again for what the parity could not cover, waits for it
//! briefly, and only then gives up and asks for a new key frame.
use crate::fec;
use crate::wire::{Missing, Shard, SHARD};
use std::collections::BTreeMap;

const BLOCK: usize = 100;
/// No frame is larger than this, and no more than this many are kept waiting.
const LARGEST: usize = 100 * 64 * SHARD;
const WAITING: u32 = 64;

/// The packets of a frame, without the time each is sent (see `stamp_sent`).
pub fn split(frame: u32, key: bool, hevc: bool, captured: u64, bytes: &[u8], parity: f32) -> Vec<Vec<u8>> {
    if bytes.is_empty() || bytes.len() > LARGEST {
        return vec![];
    }
    let pieces: Vec<&[u8]> = bytes.chunks(SHARD).collect();
    let blocks = pieces.len().div_ceil(BLOCK);
    let per = pieces.len().div_ceil(blocks);
    let mut out = Vec::with_capacity(pieces.len() * 5 / 4 + blocks);
    for (b, group) in pieces.chunks(per).enumerate() {
        // Every shard of a block has the length of its first one; the frame's length trims the last.
        let size = group[0].len();
        let padded: Vec<Vec<u8>> = group.iter().map(|g| { let mut v = g.to_vec(); v.resize(size, 0); v }).collect();
        let m = ((group.len() as f32 * parity).ceil() as usize).clamp(1, 100);
        let extra = fec::encode(&padded.iter().map(|p| p.as_slice()).collect::<Vec<_>>(), m);
        for (i, piece) in padded.iter().chain(&extra).enumerate() {
            let s = Shard {
                frame, key, hevc, block: b as u8, blocks: blocks as u8, index: i as u8, data: group.len() as u8,
                parity: m as u8, length: bytes.len() as u32, captured, sent: 0,
            };
            out.push(s.pack(piece));
        }
    }
    out
}

pub fn stamp_sent(message: &mut [u8], now: u64) {
    message[25..29].copy_from_slice(&(now as u32).to_le_bytes());
}

#[derive(Debug, Clone, PartialEq)]
pub struct Frame {
    pub number: u32,
    pub key: bool,
    pub hevc: bool,
    pub captured: u64,
    pub bytes: Vec<u8>,
}

struct Block {
    shards: Vec<Option<Vec<u8>>>,
    data: usize,
    have: usize,
}

struct Partial {
    about: Shard,
    blocks: Vec<Option<Block>>,
    first: u64,
    done: Option<Vec<u8>>,
}

#[derive(Default)]
pub struct Assembler {
    frames: BTreeMap<u32, Partial>,
    next: u32,
    started: bool,
    /// Nothing can be shown until a key frame comes.
    pub need_key: bool,
    asked: BTreeMap<u32, (u64, u8)>,
    /// How many frames the host says it has sent.
    sent: u32,
    /// When the frame now waited for was first seen to be late.
    late: Option<(u32, u64)>,
    pub rebuilt: u64,
    pub lost_frames: u64,
}

impl Assembler {
    pub fn new() -> Assembler {
        Assembler { need_key: true, ..Default::default() }
    }

    pub fn push(&mut self, s: Shard, bytes: &[u8], now: u64) {
        if self.started && s.frame < self.next || s.length as usize > LARGEST {
            return;
        }
        if self.started && s.frame > self.next + WAITING {
            // Far ahead: the player stalled. Start over from the next key frame.
            self.frames.clear();
            self.next = s.frame;
            self.need_key = true;
        }
        if self.frames.len() > WAITING as usize && !self.frames.contains_key(&s.frame) {
            self.frames.pop_first();
        }
        let p = self.frames.entry(s.frame).or_insert_with(|| Partial {
            blocks: (0..s.blocks).map(|_| None).collect(), about: s.clone(), first: now, done: None,
        });
        let a = &p.about;
        if p.done.is_some() || (a.blocks, a.length, a.key, a.hevc, a.captured) != (s.blocks, s.length, s.key, s.hevc, s.captured) {
            return;
        }
        let total = s.data as usize + s.parity as usize;
        let b = p.blocks[s.block as usize].get_or_insert_with(|| Block { shards: vec![None; total], data: s.data as usize, have: 0 });
        let size = b.shards.iter().flatten().next().map(|x| x.len());
        if b.shards.len() != total || b.data != s.data as usize || size.is_some_and(|z| z != bytes.len()) {
            return;
        }
        let slot = &mut b.shards[s.index as usize];
        if slot.is_none() {
            *slot = Some(bytes.to_vec());
            b.have += 1;
        }
        if p.blocks.iter().all(|b| b.as_ref().is_some_and(|b| b.have >= b.data)) {
            let mut out = Vec::with_capacity(s.length as usize);
            for b in p.blocks.iter_mut().flatten() {
                if b.shards[..b.data].iter().any(|x| x.is_none()) {
                    self.rebuilt += 1;
                    if !fec::rebuild(&mut b.shards, b.data) {
                        return;
                    }
                }
                for d in b.shards[..b.data].iter().flatten() {
                    out.extend(d);
                }
            }
            if out.len() < s.length as usize {
                return;
            }
            out.truncate(s.length as usize);
            p.blocks.clear();
            p.done = Some(out);
        }
    }

    pub fn sent_up_to(&mut self, count: u32) {
        // Only a frame or a few: a larger gap is a new key frame's business.
        if count > self.sent && count <= self.next.saturating_add(WAITING) {
            self.sent = count;
        }
    }

    /// Whether `ready` would give a frame.
    pub fn has_ready(&self) -> bool {
        !self.need_key && self.frames.get(&self.next).is_some_and(|p| p.done.is_some())
            || self.frames.values().any(|p| p.about.key && p.done.is_some())
    }

    /// The frames that can be decoded now, in order. `patience` is how long a missing piece is
    /// worth waiting for, in µs.
    pub fn ready(&mut self, now: u64, patience: u64) -> Vec<Frame> {
        let mut out = vec![];
        loop {
            // A complete key frame later on beats waiting for anything before it.
            let next = self.next;
            let blocked = self.need_key || self.frames.get(&next).is_none_or(|p| p.done.is_none());
            if blocked {
                let Some(k) = self.frames.iter().find(|(_, p)| p.about.key && p.done.is_some()).map(|(n, _)| *n) else { break };
                if self.started && !self.need_key {
                    self.lost_frames += (k - self.next) as u64;
                }
                self.frames.retain(|n, _| *n >= k);
                self.next = k;
                self.started = true;
                self.need_key = false;
            }
            let p = self.frames.remove(&self.next).unwrap();
            out.push(Frame { number: self.next, key: p.about.key, hevc: p.about.hevc, captured: p.about.captured, bytes: p.done.unwrap() });
            self.next += 1;
            self.late = None;
        }
        self.asked = self.asked.split_off(&self.next);
        if self.started && !self.need_key {
            // Late from when the packets of a later frame, or most of its own, have come.
            let waiting = self.frames.get(&self.next).map(|p| p.first).or_else(|| self.frames.values().next().map(|p| p.first));
            if let Some(first) = waiting {
                let since = match self.late {
                    Some((n, t)) if n == self.next => t,
                    _ => { self.late = Some((self.next, first)); first }
                };
                if now.saturating_sub(since) > patience {
                    self.need_key = true;
                    self.lost_frames += 1;
                }
            }
        }
        if self.need_key && self.started {
            // Old pieces are of no more use; a key frame is.
            let newest = self.frames.keys().last().copied().unwrap_or(self.next);
            self.frames.retain(|n, p| p.about.key || *n + 2 > newest);
        }
        out
    }

    /// What to ask for again: pieces of frames that a later packet has overtaken, at most three
    /// times and no more often than a round trip.
    pub fn missing(&mut self, now: u64, round_trip: u64) -> Vec<Missing> {
        let mut out = vec![];
        if !self.started || self.need_key {
            // A key frame being put together is still worth finishing.
            let Some(k) = self.frames.iter().filter(|(_, p)| p.about.key && p.done.is_none()).map(|(n, _)| *n).next_back() else { return out };
            self.ask(k, now, round_trip, &mut out);
            return out;
        }
        let newest = self.frames.keys().last().copied().max(self.sent.checked_sub(1));
        let Some(newest) = newest.filter(|n| *n >= self.next) else { return out };
        for n in self.next..=newest {
            if self.frames.get(&n).is_none_or(|p| p.done.is_none()) {
                self.ask(n, now, round_trip, &mut out);
            }
        }
        out
    }

    fn ask(&mut self, n: u32, now: u64, round_trip: u64, out: &mut Vec<Missing>) {
        let overtaken = self.frames.range(n + 1..).next().is_some() || n + 1 < self.sent || n + 1 == self.sent && !self.frames.contains_key(&n);
        let Some(p) = self.frames.get(&n) else {
            if overtaken && self.may_ask(n, now, round_trip) {
                out.push(Missing { frame: n, block: 0, shards: vec![] });
            }
            return;
        };
        // Nothing newer yet: give the rest of the frame time to arrive.
        if !overtaken && now.saturating_sub(p.first) < 12_000 {
            return;
        }
        let mut wanted = vec![];
        for (i, b) in p.blocks.iter().enumerate() {
            match b {
                None => wanted.push(Missing { frame: n, block: i as u8, shards: vec![] }),
                Some(b) if b.have < b.data => {
                    let short = b.data - b.have;
                    let shards = (0..b.data).filter(|&j| b.shards[j].is_none()).take(short).map(|j| j as u8).collect();
                    wanted.push(Missing { frame: n, block: i as u8, shards });
                }
                _ => {}
            }
        }
        if !wanted.is_empty() && self.may_ask(n, now, round_trip) {
            out.extend(wanted);
        }
    }

    fn may_ask(&mut self, n: u32, now: u64, round_trip: u64) -> bool {
        let a = self.asked.entry(n).or_insert((0, 0));
        if a.1 >= 3 || a.1 > 0 && now.saturating_sub(a.0) < round_trip.max(4_000) * 3 / 2 {
            return false;
        }
        *a = (now, a.1 + 1);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn bytes(n: usize, seed: u8) -> Vec<u8> {
        (0..n).map(|i| (i as u8).wrapping_mul(31) ^ seed).collect()
    }

    fn feed(a: &mut Assembler, packets: &[Vec<u8>], now: u64, keep: impl Fn(usize) -> bool) {
        for (i, p) in packets.iter().enumerate() {
            if keep(i) {
                let (s, b) = Shard::unpack(p).unwrap();
                a.push(s, b, now);
            }
        }
    }

    #[test]
    fn frames_of_every_size_come_back() {
        let mut a = Assembler::new();
        for (n, size) in [1, 40, SHARD - 1, SHARD, SHARD + 1, 5 * SHARD, 100 * SHARD, 100 * SHARD + 1, 700_123].into_iter().enumerate() {
            let data = bytes(size, n as u8);
            let mut packets = split(n as u32, n == 0, true, 5, &data, 0.1);
            assert!(packets.iter().all(|p| p.len() <= SHARD + crate::wire::SHARD_HEADER));
            packets.reverse();
            feed(&mut a, &packets, 1, |i| i % 13 != 5 || size < 5 * SHARD);
            let out = a.ready(1, 50_000);
            assert_eq!(out.len(), 1, "size {size}");
            assert_eq!(out[0].bytes, data);
        }
    }

    #[test]
    fn a_hole_is_asked_for_then_given_up() {
        let mut a = Assembler::new();
        feed(&mut a, &split(0, true, false, 0, &bytes(9000, 0), 0.1), 0, |_| true);
        assert_eq!(a.ready(0, 40_000).len(), 1);
        let lossy = split(1, false, false, 0, &bytes(9000, 1), 0.1);
        feed(&mut a, &lossy, 1000, |i| i > 2);
        feed(&mut a, &split(2, false, false, 0, &bytes(100, 2), 0.1), 2000, |_| true);
        assert!(a.ready(2000, 40_000).is_empty());
        let want = a.missing(2000, 5000);
        assert_eq!(want, vec![Missing { frame: 1, block: 0, shards: vec![0, 1] }]);
        assert!(a.missing(3000, 5000).is_empty(), "not twice within a round trip");
        // Answered: both frames come out in order.
        feed(&mut a, &lossy, 9000, |i| i < 2);
        assert_eq!(a.ready(9000, 40_000).iter().map(|f| f.number).collect::<Vec<_>>(), [1, 2]);
        // Lost with nothing after it: the host's count shows it.
        a.sent_up_to(4);
        assert_eq!(a.missing(9500, 5000), vec![Missing { frame: 3, block: 0, shards: vec![] }]);
        a.asked.clear();
        // Never answered: a key frame is asked for, and takes over.
        feed(&mut a, &split(4, false, false, 0, &bytes(100, 2), 0.1), 10_000, |_| true);
        assert!(a.ready(10_000, 40_000).is_empty());
        assert_eq!(a.missing(10_000, 5000), vec![Missing { frame: 3, block: 0, shards: vec![] }]);
        assert!(a.ready(60_000, 40_000).is_empty());
        assert!(a.need_key);
        feed(&mut a, &split(6, true, false, 0, &bytes(100, 2), 0.1), 61_000, |_| true);
        assert_eq!(a.ready(61_000, 40_000)[0].number, 6);
        assert!(!a.need_key);
    }

    #[test]
    fn hostile_shards_do_no_harm() {
        let mut a = Assembler::new();
        for i in 0..100_000u32 {
            let r = crate::random::<16>();
            let s = Shard {
                frame: i / 50 + (r[0] as u32), key: r[1] & 1 == 0, hevc: false, block: r[2] % 4, blocks: r[2] % 4 + 1, index: r[3] % 8,
                data: r[4] % 6 + 1, parity: 3, length: u32::from_le_bytes([r[5], r[6], r[7] % 3, 0]) + 1, captured: 0, sent: 0,
            };
            if let Some((s, b)) = Shard::unpack(&s.pack(&r[..(r[8] as usize % 16) + 1])) {
                a.push(s, b, i as u64 * 100);
            }
            a.ready(i as u64 * 100, 5000);
            a.missing(i as u64 * 100, 1000);
            assert!(a.frames.len() <= WAITING as usize + 2);
        }
    }
}
