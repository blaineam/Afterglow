//! How much to send. Packets that start to queue, or go missing in number, bring the bitrate
//! down at once; a clean second lets it climb a little. Parity follows the loss.
use crate::wire::Feedback;

pub struct Rate {
    pub kbps: u32,
    max: u32,
    loss: f32,
    climbing_fast: bool,
    changed: u64,
    queued: bool,
}

/// The sound's share: 48 kHz stereo as it is.
const SOUND: u32 = 1_700;

pub const LEAST: u32 = 2_700;

impl Rate {
    pub fn new(max: u32) -> Rate {
        Rate { kbps: max.min(6_000), max, loss: 0.0, climbing_fast: true, changed: 0, queued: false }
    }

    /// The new bitrate when it should change.
    pub fn heard(&mut self, f: &Feedback, now: u64) -> Option<u32> {
        if f.expected == 0 {
            return None;
        }
        let loss = 1.0 - (f.received as f32 / f.expected as f32).min(1.0);
        // One packet gone out of three says little; one in ten out of a hundred says a lot.
        let weight = (f.expected as f32 / 40.0).min(1.0);
        self.loss += (loss - self.loss) * weight * if loss > self.loss { 0.3 } else { 0.05 };
        let old = self.kbps;
        // A lost packet or two is what the parity is for; a full queue is not.
        let queued = f.queue_us > 25_000;
        if queued || self.loss > 0.12 {
            if now.saturating_sub(self.changed) > 250_000 {
                // Down to a little under what got through, but never by more than half at once.
                let through = if queued { f.kbps * 9 / 10 } else { self.kbps * 9 / 10 };
                self.kbps = through.clamp(self.kbps / 2, self.kbps * 9 / 10);
                self.climbing_fast = false;
                self.changed = now;
            }
        } else if f.queue_us < 10_000 && self.loss < 0.05 && now.saturating_sub(self.changed) > 200_000 {
            self.kbps = (self.kbps as f32 * if self.climbing_fast { 1.10 } else { 1.03 }) as u32 + 50;
            self.changed = now;
        }
        self.kbps = self.kbps.clamp(LEAST, self.max.max(LEAST));
        self.queued = f.queue_us > 10_000;
        (self.kbps != old).then(|| self.picture())
    }

    /// What is left for the encoder after the sound and the parity.
    pub fn picture(&self) -> u32 {
        ((self.kbps.saturating_sub(SOUND)) as f32 / (1.0 + self.parity())) as u32
    }

    /// Parity shards per data shard.
    pub fn parity(&self) -> f32 {
        // Loss with a queue is the queue overflowing: more parity would only feed it.
        if self.queued { 0.05 } else { (0.05 + self.loss * 2.5).min(0.3) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn falls_when_packets_queue_and_climbs_when_clear() {
        let mut r = Rate::new(40_000);
        let clear = Feedback { expected: 100, received: 100, ..Default::default() };
        let full = Feedback { queue_us: 40_000, ..clear };
        let mut now = 0;
        for _ in 0..200 { now += 50_000; r.heard(&clear, now); }
        assert_eq!(r.kbps, 40_000);
        for _ in 0..40 { now += 50_000; r.heard(&full, now); }
        assert!(r.kbps < 12_000, "{}", r.kbps);
        for _ in 0..400 { now += 50_000; r.heard(&full, now); }
        assert_eq!(r.kbps, LEAST);
    }

    #[test]
    fn a_lone_packet_lost_at_the_start_changes_nothing() {
        let mut r = Rate::new(40_000);
        r.heard(&Feedback { expected: 1, received: 0, ..Default::default() }, 1_000_000);
        assert!(r.kbps >= 6_000 && r.parity() < 0.1);
    }

    #[test]
    fn a_little_loss_costs_parity_not_picture() {
        let mut r = Rate::new(40_000);
        let mut now = 0;
        for _ in 0..400 { now += 50_000; r.heard(&Feedback { expected: 100, received: 97, ..Default::default() }, now); }
        assert!(r.kbps > 30_000);
        assert!(r.parity() > 0.1);
    }
}
