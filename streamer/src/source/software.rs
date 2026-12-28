//! A drawn test picture and OpenH264, for the tests and `--pattern`: no screen, no graphics card.
//! The picture carries its own number in black and white blocks, so a decoded frame can be
//! told from any other.
use super::{Out, Source, Video, Want};
use crate::now_us;
use openh264::encoder::{BitRate, Encoder, EncoderConfig, FrameRate, FrameType, IntraFramePeriod, UsageType, SpsPpsStrategy};
use openh264::formats::YUVBuffer;
use openh264::OpenH264API;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering::Relaxed};
use std::sync::mpsc::Sender;
use std::sync::Arc;
use std::time::{Duration, Instant};

struct Control {
    key: AtomicBool,
    kbps: AtomicU32,
    stop: AtomicBool,
}

struct Pattern(Arc<Control>);

impl Source for Pattern {
    fn key(&self) { self.0.key.store(true, Relaxed) }
    fn bitrate(&self, kbps: u32) { self.0.kbps.store(kbps, Relaxed) }
}

impl Drop for Pattern {
    fn drop(&mut self) { self.0.stop.store(true, Relaxed) }
}

fn encoder(kbps: u32, fps: u32) -> Result<Encoder, String> {
    let config = EncoderConfig::new()
        .bitrate(BitRate::from_bps(kbps * 1000)).max_frame_rate(FrameRate::from_hz(fps as f32))
        .usage_type(UsageType::ScreenContentRealTime).intra_frame_period(IntraFramePeriod::from_num_frames(0))
        .sps_pps_strategy(SpsPpsStrategy::ConstantId).skip_frames(false);
    Encoder::with_api_config(OpenH264API::from_source(), config).map_err(|e| e.to_string())
}

/// The picture: a slow gradient, a moving box, and 32 blocks along the top that spell `n`.
pub fn draw(y: &mut [u8], w: usize, h: usize, n: u32) {
    for (row, line) in y.chunks_mut(w).enumerate() {
        for (x, p) in line.iter_mut().enumerate() {
            *p = 64 + ((x / 8 + row / 8) % 96) as u8;
        }
    }
    let (bx, by) = ((n as usize * 7) % (w - 96), h / 2);
    for line in y.chunks_mut(w).skip(by).take(96) {
        line[bx..bx + 96].fill(230);
    }
    let cell = w / 32;
    for line in y.chunks_mut(w).take(cell) {
        for bit in 0..32 {
            line[bit * cell..(bit + 1) * cell].fill(if n >> bit & 1 != 0 { 235 } else { 16 });
        }
    }
}

/// The number a decoded picture carries.
pub fn read(y: &[u8], stride: usize, w: usize) -> u32 {
    let cell = w / 32;
    (0..32).fold(0, |n, bit| n | ((y[cell / 2 * stride + bit * cell + cell / 2] > 128) as u32) << bit)
}

pub fn open(want: Want, to: Sender<Out>) -> Result<Box<dyn Source>, String> {
    let c = Arc::new(Control { key: AtomicBool::new(false), kbps: AtomicU32::new(want.kbps), stop: AtomicBool::new(false) });
    let (control, w, h, fps) = (c.clone(), (want.width & !31) as usize, (want.height & !1) as usize, want.fps);
    let mut kbps = want.kbps;
    let mut e = encoder(kbps, fps)?;
    std::thread::spawn(move || {
        let mut planes = vec![128u8; w * h * 3 / 2];
        let start = Instant::now();
        for n in 0u32.. {
            let due = start + Duration::from_micros(n as u64 * 1_000_000 / fps as u64);
            if let Some(d) = due.checked_duration_since(Instant::now()) { std::thread::sleep(d) }
            if control.stop.load(Relaxed) { return }
            // A new bitrate by a new encoder, which also makes a key frame: only for a real change.
            let asked = control.kbps.load(Relaxed);
            if asked < kbps * 7 / 10 || asked > kbps * 3 / 2 {
                kbps = asked;
                if let Ok(new) = encoder(kbps, fps) { e = new }
            }
            let captured = now_us();
            draw(&mut planes[..w * h], w, h, n);
            if control.key.swap(false, Relaxed) { e.force_intra_frame() }
            let yuv = YUVBuffer::from_vec(planes.clone(), w, h);
            let made = match e.encode(&yuv) {
                Ok(b) => Video { key: matches!(b.frame_type(), FrameType::IDR | FrameType::I), bytes: b.to_vec(), hevc: false, captured },
                Err(e) => { let _ = to.send(Out::Failed(e.to_string())); return }
            };
            if !made.bytes.is_empty() && to.send(Out::Video(made)).is_err() { return }
            // A quiet 440 Hz tone, one frame's worth.
            let count = 48_000 / fps;
            let pcm: Vec<u8> = (0..count).flat_map(|i| {
                let t = (n as u64 * count as u64 + i as u64) as f32 / 48_000.0;
                let v = ((t * 440.0 * std::f32::consts::TAU).sin() * 3000.0) as i16;
                [v.to_le_bytes(), v.to_le_bytes()].concat()
            }).collect();
            if to.send(Out::Audio(pcm)).is_err() { return }
        }
    });
    Ok(Box::new(Pattern(c)))
}
