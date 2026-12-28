//! Where the picture and sound come from. A source captures and encodes on its own threads and
//! sends what it makes down a channel; it exists only while a phone is watching.
use std::sync::mpsc::Sender;

#[cfg(feature = "software-encoder")]
pub mod software;
#[cfg(target_os = "macos")]
pub mod macos;
#[cfg(windows)]
pub mod windows;

/// One encoded frame, Annex B, parameter sets included with every key frame.
pub struct Video {
    pub bytes: Vec<u8>,
    pub key: bool,
    pub hevc: bool,
    /// `now_us()` when the screen held this picture.
    pub captured: u64,
}

pub enum Out {
    Video(Video),
    /// 48 kHz stereo, 16-bit little-endian, any length.
    Audio(Vec<u8>),
    Failed(String),
}

#[derive(Clone, Copy, Debug)]
pub struct Want {
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub hevc: bool,
    pub kbps: u32,
}

pub trait Source: Send + Sync {
    /// The next frame must be a key frame.
    fn key(&self);
    fn bitrate(&self, kbps: u32);
}

pub type Open = Box<dyn Fn(Want, Sender<Out>) -> Result<Box<dyn Source>, String> + Send + Sync>;

/// `w` x `h` made to fit in `max_w` x `max_h`, even both ways.
pub fn fit(w: u32, h: u32, max_w: u32, max_h: u32) -> (u32, u32) {
    let s = (max_w as f64 / w as f64).min(max_h as f64 / h as f64).min(1.0);
    (((w as f64 * s) as u32 & !1).max(2), ((h as f64 * s) as u32 & !1).max(2))
}

/// This system's own screen.
pub fn screen() -> Option<Open> {
    #[cfg(target_os = "macos")]
    return Some(Box::new(macos::open));
    #[cfg(windows)]
    return Some(Box::new(windows::open));
    #[cfg(not(any(target_os = "macos", windows)))]
    None
}

/// Whether an Annex B frame is a key frame, and whether it carries its parameter sets.
pub fn looks(bytes: &[u8], hevc: bool) -> (bool, bool) {
    let (mut key, mut sets) = (false, false);
    for i in 0..bytes.len().saturating_sub(3) {
        if bytes[i..i + 3] == [0, 0, 1] {
            let b = bytes[i + 3];
            let kind = if hevc { b >> 1 & 63 } else { b & 31 };
            key |= if hevc { (16..=21).contains(&kind) } else { kind == 5 };
            sets |= kind == if hevc { 33 } else { 7 };
        }
    }
    (key, sets)
}

/// A BGRA picture made smaller (nearest pixel) and turned into NV12, BT.709 video range.
pub fn nv12(from: &[u8], pitch: usize, w: usize, h: usize, to: &mut [u8], tw: usize, th: usize) {
    let (y, uv) = to.split_at_mut(tw * th);
    let pixel = |x: usize, r: usize| {
        let i = (r * h / th) * pitch + (x * w / tw) * 4;
        (from[i] as i32, from[i + 1] as i32, from[i + 2] as i32)
    };
    for r in 0..th {
        for x in 0..tw {
            let (b, g, red) = pixel(x, r);
            y[r * tw + x] = (16 + ((47 * red + 157 * g + 16 * b + 128) >> 8)) as u8;
        }
    }
    for r in 0..th / 2 {
        for x in 0..tw / 2 {
            let (b, g, red) = pixel(2 * x, 2 * r);
            uv[r * tw + 2 * x] = (128 + ((-26 * red - 86 * g + 112 * b + 128) >> 8)) as u8;
            uv[r * tw + 2 * x + 1] = (128 + ((112 * red - 102 * g - 10 * b + 128) >> 8)) as u8;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frames_say_what_they_are() {
        assert_eq!(looks(&[0, 0, 0, 1, 0x67, 9, 0, 0, 1, 0x68, 9, 0, 0, 1, 0x65, 9], false), (true, true));
        assert_eq!(looks(&[0, 0, 0, 1, 0x41, 9], false), (false, false));
        assert_eq!(looks(&[0, 0, 0, 1, 0x26, 1, 9], true), (true, false));
    }

    #[test]
    fn colours_come_out_right() {
        for (bgra, want) in [([255u8, 255, 255, 255], [235u8, 128, 128]), ([0, 0, 0, 255], [16, 128, 128]), ([0, 0, 255, 255], [63, 102, 240])] {
            let mut out = vec![0; 4 * 2 * 3 / 2];
            nv12(&bgra.repeat(8 * 4), 32, 8, 4, &mut out, 4, 2);
            for (got, want) in [(out[0], want[0]), (out[7], want[0]), (out[8], want[1]), (out[9], want[2])] {
                assert!(got.abs_diff(want) <= 1, "{got} is not {want}");
            }
        }
    }

    #[test]
    fn pictures_fit() {
        assert_eq!(fit(3840, 2160, 1920, 1080), (1920, 1080));
        assert_eq!(fit(3440, 1440, 1920, 1080), (1920, 802));
        assert_eq!(fit(1280, 720, 1920, 1080), (1280, 720));
    }
}
