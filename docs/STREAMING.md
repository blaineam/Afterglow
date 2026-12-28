# Your computer's screen in the viewer

The Computer window shows a PC's or Mac's whole screen on a very large one a few metres away, with
its sound, and lets the phone's controllers play its games. Two programs talk to each other:

- **`streamer/`** runs on the computer. Rust, one file of about 1.6 MB, nothing to install beside it.
- **`app/Packages/AfterglowStream`** is the player: Swift, Apple's own frameworks only.
  `app/Afterglow/Stream` puts it in the viewer.

Both are this project's own code. Nothing comes from Moonlight, Sunshine or GameStream (GPL-3.0),
or from TailRemote (AGPL-3.0, another author's). The streamer's libraries are MIT, Apache-2.0 or
BSD; the picture is encoded and decoded by each system's own encoders and decoders.

## Using it

1. Run `afterglow-streamer` on the computer. It shows a code.
2. In the viewer open Apps, Computer, Pair a computer, and look at the code.

After that the computer is in the list. `--pair` shows a code for another phone, `--forget` forgets
them all, `--view-only` ignores the phone's input.

**Away from home**, run Tailscale (or any WireGuard VPN) on both. The code holds the computer's
Tailscale address too when Tailscale was running at the time, and the phone tries every address it
knows. There is no server of ours, no account and no port to open.

**Controllers.** On Linux, games see an Xbox controller. On Windows they do when
[ViGEmBus](https://github.com/nefarius/ViGEmBus) is installed (BSD-3; its author stopped work on it
in 2023). Without it, and on a Mac, the first controller presses keys instead: the left stick is
W A S D, the right one the mouse, the triggers its buttons. Hold Start and Select for a second to
take the controller back for Afterglow's own windows, and again to give it to the computer.

## What the store allows

App Review guideline 4.2.7 limits an app that mirrors *specific software or services* to the local
network. A generic mirror of the whole computer is not held to that. So this shows the whole
screen, has no list of games and no store, and pairs by looking at the computer in person.

Protected video (Netflix, Disney+, Prime Video) shows black when a computer's screen is captured,
and nothing here tries to change that.

## The wire

UDP, one port (47811), packets of at most 1200 bytes. Numbers are little-endian.

**Joining** is the [Noise](https://noiseprotocol.org) handshake `IK` with Curve25519,
ChaCha20-Poly1305 and SHA-256; for pairing, `IKpsk1` with the code's 16-byte secret, hashed with a
label, as the pre-shared key. The prologue is `afterglow-stream-1`.

| Packet | Bytes |
| --- | --- |
| Question | kind (1 paired, 2 pairing), phone's index u32, Noise message, stamp (16) |
| Answer | 3, computer's index u32, phone's index u32, Noise message |
| Data | 4, receiver's index u32, packet number u64, sealed message |

The *stamp* is an HMAC keyed by the computer's public key: a packet from someone who does not know
that key is dropped before any costly work. The question carries the time, the size wanted and the
phone's name, padded so that the answer is never the larger of the two.

**Messages**, by their first byte. From the computer: video shard 1, sound 2, status 3, pong 4,
rumble 5, path question 6, goodbye 7, events seen 8. From the phone: ping 0x41, feedback 0x42,
controller 0x43, keyboard and mouse 0x44, path answer 0x45, missing pieces 0x46. `wire.rs` and
`Wire.swift` have the fields.

**Picture.** Each frame is cut into blocks of at most 100 shards with Reed-Solomon parity after
them, and sent at about six times the bitrate so that a router's buffer is not hit at once. The
phone rebuilds what it can, asks again for the rest (up to three times), waits about two round
trips, never over 100 ms, and then asks for a key frame. The bitrate falls to just under what gets
through as soon as packets start to queue, and climbs slowly when they stop.

**Controllers** are sent whole, at once on a change and every 8 ms while anything is held, so a
lost packet is made good by the next. Keys and mouse are numbered and sent until acknowledged.
Everything held is let go within half a second to a second of silence.

## What keeps strangers out

- Only phones that have read a code off the screen can connect. A code works once, for five minutes.
- The computer answers nobody else, not even with an error.
- Each session has new keys; recorded packets can't be played again, and changed ones are dropped.
- When the phone's address changes, the picture follows only after the new address has answered a
  question, so a copied packet can't aim the stream at someone else.
- The code can only hold numeric addresses, never a name or a link.
- Keys are kept in the phone's Keychain (this phone only) and in a file only the computer's user can
  read.

`streamer/tests/session.rs` tries each of these. A paired phone can do whatever a person at the
keyboard could, so `--forget` is there for a lost phone.

## What has been measured (28 December 2026)

On made-up networks between two programs on one computer, 60 frames a second, from the moment a
frame is captured to the moment all of it has arrived. No encoder, decoder, Wi-Fi radio or display:

| Network | Whole frames | Middle | 95% | Ends at |
| --- | --- | --- | --- | --- |
| Same computer | 480 of 480 | 3.2 ms | 3.5 ms | 40 Mbit/s |
| Good Wi-Fi (2 ms jitter, 0.1% loss) | 480 of 480 | 6.1 ms | 6.6 ms | 40 Mbit/s |
| Busy Wi-Fi (8 ms jitter, 2% loss in bursts) | 479 of 480 | 12.5 ms | 19.3 ms | 40 Mbit/s |
| Away (40 ms round trip, 0.5% loss) | 480 of 480 | 33.7 ms | 35.0 ms | 30 Mbit/s |
| Cellular (60 ms round trip, 8 Mbit/s, 1% loss) | 440 of 480 | 46.3 ms | 126 ms | 6.2 Mbit/s |

With encoding and decoding, on the same machine, 1080p, middle values: 14 ms on a hosted Windows
machine's own screen with Microsoft's software encoder, 3 ms and 8 ms in two runs on a hosted Mac's
own screen (the second, on a loaded machine, had pauses of up to 0.9 s), and 24 ms for the Swift
player with the software-encoded test picture.

**Not measured:** a real iPhone, headset, controller, graphics card, Wi-Fi or Tailscale link, and
the time the phone's display adds.

## Tests

```sh
cd streamer && cargo test --features software-encoder          # both halves of the protocol, pairing, attacks
cargo test --release --test networks -- --nocapture --test-threads 1   # made-up bad networks
cargo build --release --features software-encoder
cd ../app/Packages/AfterglowStream && STREAMER=../../../streamer/target/release/afterglow-streamer swift test
zsh Tools/try_stream.sh                                        # the app itself, in the Simulator
node ../_shared/soren/soren.mjs run Afterglow stream-windows   # the streamer on Windows 11, on the NAS
```

`stream-windows` boots a fresh Windows 11 VM on the NAS and runs `streamer/examples/checkup.rs`
there against the released program: pairing, the decoded picture's colours, every controller input
as the keys and mouse a window receives, the keyboard, letting go when a phone goes quiet, and the
time from a button to the changed picture. CI builds the two programs; the VM has no network, so
both ends run inside it. It does not try sound (the VM has no sound card), a graphics card's
encoder, a network, or the iPhone app. `checkup.exe` also runs on a real PC, with `scene.ps1` and
`afterglow-streamer.exe` beside it, where it tries the sound as well; it takes over the screen,
keyboard and mouse for half a minute.
