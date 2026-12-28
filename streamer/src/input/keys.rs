//! Keyboard usages as each system names them, and a controller played as keys and mouse for a
//! computer that has no virtual controller.
use super::Sink;
use crate::wire::{Event, Pad};

/// USB HID usage to (Linux key code, Windows scan code with 0xE000 for extended, macOS key code).
const TABLE: &[(u16, u16, u16, u16)] = &[
    (0x04, 30, 0x1e, 0), (0x05, 48, 0x30, 11), (0x06, 46, 0x2e, 8), (0x07, 32, 0x20, 2), (0x08, 18, 0x12, 14), (0x09, 33, 0x21, 3),
    (0x0a, 34, 0x22, 5), (0x0b, 35, 0x23, 4), (0x0c, 23, 0x17, 34), (0x0d, 36, 0x24, 38), (0x0e, 37, 0x25, 40), (0x0f, 38, 0x26, 37),
    (0x10, 50, 0x32, 46), (0x11, 49, 0x31, 45), (0x12, 24, 0x18, 31), (0x13, 25, 0x19, 35), (0x14, 16, 0x10, 12), (0x15, 19, 0x13, 15),
    (0x16, 31, 0x1f, 1), (0x17, 20, 0x14, 17), (0x18, 22, 0x16, 32), (0x19, 47, 0x2f, 9), (0x1a, 17, 0x11, 13), (0x1b, 45, 0x2d, 7),
    (0x1c, 21, 0x15, 16), (0x1d, 44, 0x2c, 6),
    (0x1e, 2, 0x02, 18), (0x1f, 3, 0x03, 19), (0x20, 4, 0x04, 20), (0x21, 5, 0x05, 21), (0x22, 6, 0x06, 23), (0x23, 7, 0x07, 22),
    (0x24, 8, 0x08, 26), (0x25, 9, 0x09, 28), (0x26, 10, 0x0a, 25), (0x27, 11, 0x0b, 29),
    (0x28, 28, 0x1c, 36), (0x29, 1, 0x01, 53), (0x2a, 14, 0x0e, 51), (0x2b, 15, 0x0f, 48), (0x2c, 57, 0x39, 49),
    (0x2d, 12, 0x0c, 27), (0x2e, 13, 0x0d, 24), (0x2f, 26, 0x1a, 33), (0x30, 27, 0x1b, 30), (0x31, 43, 0x2b, 42), (0x33, 39, 0x27, 41),
    (0x34, 40, 0x28, 39), (0x35, 41, 0x29, 50), (0x36, 51, 0x33, 43), (0x37, 52, 0x34, 47), (0x38, 53, 0x35, 44), (0x39, 58, 0x3a, 57),
    (0x3a, 59, 0x3b, 122), (0x3b, 60, 0x3c, 120), (0x3c, 61, 0x3d, 99), (0x3d, 62, 0x3e, 118), (0x3e, 63, 0x3f, 96), (0x3f, 64, 0x40, 97),
    (0x40, 65, 0x41, 98), (0x41, 66, 0x42, 100), (0x42, 67, 0x43, 101), (0x43, 68, 0x44, 109), (0x44, 87, 0x57, 103), (0x45, 88, 0x58, 111),
    (0x4a, 102, 0xe047, 115), (0x4b, 104, 0xe049, 116), (0x4c, 111, 0xe053, 117), (0x4d, 107, 0xe04f, 119), (0x4e, 109, 0xe051, 121),
    (0x4f, 106, 0xe04d, 124), (0x50, 105, 0xe04b, 123), (0x51, 108, 0xe050, 125), (0x52, 103, 0xe048, 126),
    (0xe0, 29, 0x1d, 59), (0xe1, 42, 0x2a, 56), (0xe2, 56, 0x38, 58), (0xe3, 125, 0xe05b, 55),
    (0xe4, 97, 0xe01d, 62), (0xe5, 54, 0x36, 60), (0xe6, 100, 0xe038, 61), (0xe7, 126, 0xe05c, 54),
];

fn row(usage: u16) -> Option<&'static (u16, u16, u16, u16)> {
    TABLE.iter().find(|r| r.0 == usage)
}
pub fn linux(usage: u16) -> Option<u16> { row(usage).map(|r| r.1) }
pub fn windows(usage: u16) -> Option<u16> { row(usage).map(|r| r.2) }
pub fn mac(usage: u16) -> Option<u16> { row(usage).map(|r| r.3) }
pub fn all_linux() -> impl Iterator<Item = u16> { TABLE.iter().map(|r| r.1) }

/// XInput's buttons.
pub mod button {
    pub const UP: u16 = 0x0001;
    pub const DOWN: u16 = 0x0002;
    pub const LEFT: u16 = 0x0004;
    pub const RIGHT: u16 = 0x0008;
    pub const START: u16 = 0x0010;
    pub const BACK: u16 = 0x0020;
    pub const L3: u16 = 0x0040;
    pub const R3: u16 = 0x0080;
    pub const LB: u16 = 0x0100;
    pub const RB: u16 = 0x0200;
    pub const GUIDE: u16 = 0x0400;
    pub const A: u16 = 0x1000;
    pub const B: u16 = 0x2000;
    pub const X: u16 = 0x4000;
    pub const Y: u16 = 0x8000;
}

/// The first controller as WASD, mouse look and the usual keys.
#[derive(Default)]
pub struct AsKeys {
    held: Vec<Event>,
    look: (f32, f32),
}

impl AsKeys {
    pub fn pad(&mut self, p: &Pad, sink: &mut dyn Sink) {
        use button::*;
        if p.index != 0 {
            return;
        }
        let half = 12_000;
        let key = |usage| Event::Key { usage, down: true };
        let click = |button| Event::Button { button, down: true };
        let on = |b: u16| p.buttons & b != 0;
        let now: Vec<Event> = [
            (p.sticks[1] > half, key(0x1a)), (p.sticks[1] < -half, key(0x16)), (p.sticks[0] < -half, key(0x04)), (p.sticks[0] > half, key(0x07)),
            (on(UP), key(0x52)), (on(DOWN), key(0x51)), (on(LEFT), key(0x50)), (on(RIGHT), key(0x4f)),
            (on(A), key(0x2c)), (on(B), key(0x29)), (on(X), key(0x15)), (on(Y), key(0x08)), (on(LB), key(0x14)), (on(RB), key(0x09)),
            (on(START), key(0x28)), (on(BACK), key(0x2b)), (on(L3), key(0xe1)), (on(R3), key(0xe0)),
            (p.triggers[1] > 60, click(0)), (p.triggers[0] > 60, click(1)),
        ].into_iter().filter(|x| x.0).map(|x| x.1).collect();
        for e in self.held.iter().filter(|e| !now.contains(e)) {
            sink.event(match *e {
                Event::Key { usage, .. } => Event::Key { usage, down: false },
                Event::Button { button, .. } => Event::Button { button, down: false },
                other => other,
            });
        }
        for e in now.iter().filter(|e| !self.held.contains(e)) {
            sink.event(*e);
        }
        self.held = now;
        let curve = |v: i16| { let v = v as f32 / 32767.0; if v.abs() < 0.15 { 0.0 } else { v * v.abs() * 1400.0 } };
        self.look = (curve(p.sticks[2]), -curve(p.sticks[3]));
    }

    /// Mouse points a second asked for by the right stick.
    pub fn look(&self) -> (f32, f32) {
        self.look
    }
}

/// Moves the mouse for as long as the stick is held, two hundred times a second.
pub struct Look(std::sync::Arc<std::sync::Mutex<Option<(f32, f32)>>>);

impl Look {
    pub fn new(nudge: fn(i16, i16)) -> Look {
        let speed = std::sync::Arc::new(std::sync::Mutex::new(Some((0.0f32, 0.0f32))));
        let s = speed.clone();
        std::thread::spawn(move || {
            let mut rest = (0.0f32, 0.0f32);
            loop {
                std::thread::sleep(std::time::Duration::from_millis(5));
                let Some(v) = *s.lock().unwrap() else { return };
                rest = (rest.0 + v.0 * 0.005, rest.1 + v.1 * 0.005);
                let whole = (rest.0.trunc(), rest.1.trunc());
                if whole != (0.0, 0.0) {
                    nudge(whole.0 as i16, whole.1 as i16);
                    rest = (rest.0 - whole.0, rest.1 - whole.1);
                }
            }
        });
        Look(speed)
    }
    pub fn set(&self, speed: (f32, f32)) {
        *self.0.lock().unwrap() = Some(speed);
    }
}

impl Drop for Look {
    fn drop(&mut self) { *self.0.lock().unwrap() = None }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::input::tests::Recorder;

    #[test]
    fn a_controller_plays_as_keys() {
        let r = Recorder::default();
        let mut k = AsKeys::default();
        k.pad(&Pad { connected: true, buttons: button::A, sticks: [0, 32767, 32767, 0], triggers: [0, 255], ..Default::default() }, &mut r.clone());
        k.pad(&Pad { connected: true, ..Default::default() }, &mut r.clone());
        let down = |usage| Event::Key { usage, down: true };
        let up = |usage| Event::Key { usage, down: false };
        assert_eq!(r.0.lock().unwrap().0, [down(0x1a), down(0x2c), Event::Button { button: 0, down: true }, up(0x1a), up(0x2c), Event::Button { button: 0, down: false }]);
        assert_eq!(k.look(), (0.0, 0.0));
    }

    #[test]
    fn every_key_has_one_code_on_each_system() {
        for (i, a) in TABLE.iter().enumerate() {
            for b in &TABLE[i + 1..] {
                assert!(a.0 != b.0 && a.1 != b.1 && a.2 != b.2 && a.3 != b.3, "{a:?} {b:?}");
            }
        }
    }
}
