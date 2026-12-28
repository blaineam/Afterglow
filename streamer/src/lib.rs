//! Afterglow Streamer: shows this computer's screen in Afterglow XR. The wire format is in
//! `docs/STREAMING.md`; `client` is the reference player that the tests and `afterglow-check` use.
pub mod assemble;
pub mod client;
pub mod crypto;
pub mod fec;
pub mod host;
pub mod input;
pub mod pair;
pub mod rate;
pub mod source;
pub mod wire;

use std::sync::OnceLock;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

/// Microseconds since this process started, on a clock that never goes back.
pub fn now_us() -> u64 {
    static START: OnceLock<Instant> = OnceLock::new();
    START.get_or_init(Instant::now).elapsed().as_micros() as u64 + 1
}

/// Microseconds since 1970, for the handshake's replay check.
pub fn unix_us() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_micros() as u64).unwrap_or(1)
}

/// Says something to whoever is watching the window, if anyone is.
pub fn say(text: &str) {
    use std::io::Write;
    let _ = writeln!(std::io::stdout(), "{text}");
}

pub fn random<const N: usize>() -> [u8; N] {
    let mut b = [0u8; N];
    getrandom::fill(&mut b).expect("the system's random numbers");
    b
}
