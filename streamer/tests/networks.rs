//! How the stream holds up on made-up networks. `cargo test --release --test networks -- --nocapture --test-threads 1`
//! prints the table in docs/STREAMING.md. Ages are from "captured" to "every byte is here": no
//! encoder, decoder or screen.
mod common;
use afterglow_streamer::client::Client;
use common::*;

fn try_path(name: &str, path: Path, kbps: u32) -> (usize, f64, f64) {
    let (host, address, phone, public) = paired(Box::new(bytes), Box::new(Recorder::default()));
    let via = network(address, path);
    let mut c = Client::join(&phone, &public, &[via], None, &ask(kbps)).unwrap();
    let ages = watch(&mut c, 9.0);
    let n = &c.numbers;
    println!("{name:<34} {:>4} of 480 frames, middle {:>5.1} ms, 95% {:>5.1} ms, 99% {:>6.1} ms, {:>3.1} Mbit/s, {:.1}% lost, {} rebuilt, {} asked again, {} given up",
        ages.len(), ms(&ages, 0.5), ms(&ages, 0.95), ms(&ages, 0.99), n.host_kbps as f64 / 1000.0,
        n.lost_packets as f64 * 100.0 / (n.packets + n.lost_packets).max(1) as f64, n.rebuilt, n.asked_again, n.lost_frames);
    host.stop();
    (ages.len(), ms(&ages, 0.5), ms(&ages, 0.95))
}

#[test]
fn home_cable() {
    let (frames, middle, _) = try_path("Same computer", Path::default(), 40_000);
    assert!(frames > 470 && middle < 8.0);
}
#[test]
fn home_wifi() {
    let (frames, middle, _) = try_path("Good Wi-Fi (2 ms, 0.1% loss)", Path { delay_ms: 1.0, jitter_ms: 2.0, loss: 0.001, burst: 0.0, mbps: 200.0 }, 40_000);
    assert!(frames > 465 && middle < 14.0);
}
#[test]
fn busy_wifi() {
    let (frames, ..) = try_path("Busy Wi-Fi (8 ms jitter, 2% bursts)", Path { delay_ms: 2.0, jitter_ms: 8.0, loss: 0.005, burst: 0.004, mbps: 80.0 }, 40_000);
    assert!(frames > 440);
}
#[test]
fn away() {
    let (frames, middle, _) = try_path("Away (40 ms round trip, 0.5% loss)", Path { delay_ms: 20.0, jitter_ms: 6.0, loss: 0.005, burst: 0.0, mbps: 50.0 }, 30_000);
    assert!(frames > 450 && middle < 45.0);
}
#[test]
fn narrow() {
    // The bitrate must find its way down to a link narrower than it would like.
    let (frames, _, late) = try_path("Cellular (60 ms, 8 Mbit/s, 1% loss)", Path { delay_ms: 30.0, jitter_ms: 10.0, loss: 0.01, burst: 0.0, mbps: 8.0 }, 30_000);
    assert!(frames > 300 && late < 250.0);
}
