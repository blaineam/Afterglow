//! A host and a player over a real socket: pairing, who is kept out, input, and moving networks.
mod common;
use afterglow_streamer::{client::Client, crypto::{self, Keys}, pair::Store, random, wire::{self, Event, Pad}};
use common::*;
use std::net::UdpSocket;
use std::sync::atomic::Ordering::Relaxed;
use std::time::Duration;

#[test]
fn a_new_phone_pairs_once_and_then_connects_without_the_code() {
    let (host, address) = start(Store::memory(), Box::new(bytes), Box::new(Recorder::default()));
    let (phone, stranger) = (Keys::new(), Keys::new());
    let code = host.invite();
    assert!(Client::join(&phone, &code.host, &[address], None, &ask(5000)).is_err(), "not before pairing");
    assert!(Client::join(&stranger, &code.host, &[address], Some(&random::<16>()), &ask(5000)).is_err(), "not with a guess");
    assert_eq!(host.phones(), 0);
    let mut c = Client::join(&phone, &code.host, &[address], Some(&code.secret), &ask(5000)).unwrap();
    assert!(!watch(&mut c, 1.3).is_empty());
    assert_eq!(host.phones(), 1);
    assert!(Client::join(&stranger, &code.host, &[address], Some(&code.secret), &ask(5000)).is_err(), "the code works once");
    c.send(&[wire::BYE]);
    std::thread::sleep(Duration::from_millis(100));
    let mut c = Client::join(&phone, &code.host, &[address], None, &ask(5000)).unwrap();
    assert!(!watch(&mut c, 1.3).is_empty());
    host.stop();
}

#[test]
fn strangers_hear_nothing_and_disturb_nothing() {
    let (host, address, phone, public) = paired(Box::new(bytes), Box::new(Recorder::default()));
    let mut c = Client::join(&phone, &public, &[address], None, &ask(5000)).unwrap();
    watch(&mut c, 0.3);
    let s = UdpSocket::bind("127.0.0.1:0").unwrap();
    s.set_read_timeout(Some(Duration::from_millis(300))).unwrap();
    // Noise of every size and kind, a stranger who knows the host's key, and one who doesn't.
    for i in 0..20_000usize {
        let r = random::<256>();
        let mut p = r[..i % 256].to_vec();
        if let Some(k) = p.first_mut() { *k = (i % 6) as u8 }
        s.send_to(&p, address).unwrap();
        if i % 200 == 0 { c.poll(); }
    }
    for key in [public, Keys::new().public] {
        s.send_to(&crypto::hello(&Keys::new(), &key, None, 1, &ask(1)).0, address).unwrap();
    }
    let mut b = [0u8; 2048];
    assert!(s.recv_from(&mut b).is_err(), "the host answered a stranger");
    assert!(watch(&mut c, 1.5).len() > 20, "the picture went on");
    host.stop();
}

#[test]
fn a_recorded_connection_cannot_be_played_again() {
    let (host, address, phone, public) = paired(Box::new(bytes), Box::new(Recorder::default()));
    let mut hello = ask(5000);
    hello.time = afterglow_streamer::unix_us();
    let (question, state) = crypto::hello(&phone, &public, None, 3, &hello);
    let s = UdpSocket::bind("127.0.0.1:0").unwrap();
    s.set_read_timeout(Some(Duration::from_millis(300))).unwrap();
    let mut b = [0u8; 2048];
    s.send_to(&question, address).unwrap();
    let (n, _) = s.recv_from(&mut b).unwrap();
    assert!(n <= question.len(), "an answer larger than the question");
    let (channel, _) = crypto::finish(state, &b[..n], 3).unwrap();
    let ping = channel.seal(&[wire::PING, 0, 0, 0, 0, 0, 0, 0, 0]);
    s.send_to(&ping, address).unwrap();
    assert!(s.recv_from(&mut b).is_ok());
    let other = UdpSocket::bind("127.0.0.1:0").unwrap();
    other.set_read_timeout(Some(Duration::from_millis(300))).unwrap();
    other.send_to(&question, address).unwrap();
    other.send_to(&ping, address).unwrap();
    assert!(other.recv_from(&mut b).is_err(), "a recording was answered");
    host.stop();
}

#[test]
fn a_copied_question_does_not_aim_the_picture_elsewhere() {
    let (host, address, phone, public) = paired(Box::new(bytes), Box::new(Recorder::default()));
    let mut hello = ask(5000);
    hello.time = afterglow_streamer::unix_us();
    let (question, state) = crypto::hello(&phone, &public, None, 3, &hello);
    let (real, thief) = (UdpSocket::bind("127.0.0.1:0").unwrap(), UdpSocket::bind("127.0.0.1:0").unwrap());
    for s in [&real, &thief] { s.set_read_timeout(Some(Duration::from_millis(300))).unwrap() }
    let mut b = [0u8; 2048];
    real.send_to(&question, address).unwrap();
    let (n, _) = real.recv_from(&mut b).unwrap();
    let (channel, _) = crypto::finish(state, &b[..n], 3).unwrap();
    thief.send_to(&question, address).unwrap();
    assert!(thief.recv_from(&mut b).unwrap().0 <= question.len());
    real.send_to(&channel.seal(&[wire::PING, 0, 0, 0, 0, 0, 0, 0, 0]), address).unwrap();
    let mut got = 0;
    while got < 20_000 { got += real.recv_from(&mut b).unwrap().0 }
    assert!(thief.recv_from(&mut b).is_err(), "the picture went to the copy");
    host.stop();
}

#[test]
fn pads_and_keys_arrive_once_in_order_and_let_go() {
    let r = Recorder::default();
    let (host, address, phone, public) = paired(Box::new(bytes), Box::new(r.clone()));
    let mut c = Client::join(&phone, &public, &[address], None, &ask(2000)).unwrap();
    let keys: Vec<Event> = (0..20).map(|i| Event::Key { usage: 4 + i, down: true }).collect();
    for _ in 0..3 { c.send(&wire::pack_events(0, &keys[..10])) }
    c.send(&wire::pack_events(15, &keys[15..])); // a gap: not done yet
    c.send(&wire::pack_events(5, &keys[5..]));
    for n in 1..5u32 {
        c.send(&Pad { index: 0, sequence: n, connected: true, buttons: n as u16, ..Default::default() }.pack());
    }
    watch(&mut c, 0.2);
    assert_eq!(c.seen_events, 20);
    assert_eq!(r.0.lock().unwrap().0, keys);
    assert_eq!(r.0.lock().unwrap().1.last().unwrap().buttons, 4);
    // Then silence, as when the phone's battery dies.
    std::thread::sleep(Duration::from_millis(1300));
    let seen = r.0.lock().unwrap().clone();
    assert_eq!(seen.0.len(), 40);
    assert!(seen.0[20..].iter().all(|e| matches!(e, Event::Key { down: false, .. })));
    assert_eq!(seen.1.last().unwrap().buttons, 0);
    host.stop();
}

#[test]
fn the_picture_follows_the_phone_to_a_new_network() {
    let (host, address, phone, public) = paired(Box::new(bytes), Box::new(Recorder::default()));
    let mut c = Client::join(&phone, &public, &[address], None, &ask(5000)).unwrap();
    assert!(watch(&mut c, 1.2).len() > 5);
    let new = UdpSocket::bind("127.0.0.1:0").unwrap();
    new.set_read_timeout(Some(Duration::from_millis(1))).unwrap();
    c.socket = new;
    assert!(watch(&mut c, 2.0).len() > 30);
    host.stop();
}

#[test]
fn a_copied_packet_does_not_aim_the_picture_elsewhere() {
    let (host, address, phone, public) = paired(Box::new(bytes), Box::new(Recorder::default()));
    let mut c = Client::join(&phone, &public, &[address], None, &ask(5000)).unwrap();
    watch(&mut c, 0.3);
    // Someone on the path holds back a genuine packet and sends it from another address first.
    let thief = UdpSocket::bind("127.0.0.1:0").unwrap();
    thief.set_read_timeout(Some(Duration::from_millis(400))).unwrap();
    thief.send_to(&c.channel.seal(&[wire::PING, 0, 0, 0, 0, 0, 0, 0, 0]), address).unwrap();
    let mut b = [0u8; 2048];
    let mut got = 0;
    while let Ok((n, _)) = thief.recv_from(&mut b) { got += n }
    assert!(got < 200, "{got} bytes went elsewhere");
    assert!(watch(&mut c, 1.5).len() > 20);
    host.stop();
}

#[test]
fn a_flood_of_first_packets_does_not_stop_the_picture() {
    let (host, address, phone, public) = paired(Box::new(bytes), Box::new(Recorder::default()));
    let mut c = Client::join(&phone, &public, &[address], None, &ask(5000)).unwrap();
    watch(&mut c, 0.3);
    // The worst case: the flood knows the host's key, so every packet passes the cheap check.
    let flood = std::thread::spawn(move || {
        let s = UdpSocket::bind("127.0.0.1:0").unwrap();
        let packets: Vec<_> = (0..50).map(|i| crypto::hello(&Keys::new(), &public, None, i, &ask(1)).0).collect();
        let start = std::time::Instant::now();
        while start.elapsed().as_secs_f64() < 2.0 {
            for p in &packets { let _ = s.send_to(p, address); }
            std::thread::sleep(Duration::from_millis(5));
        }
    });
    let ages = watch(&mut c, 2.0);
    flood.join().unwrap();
    assert!(ages.len() > 50, "{} frames", ages.len());
    assert!(host.refused.load(Relaxed) > 5000);
    host.stop();
}
