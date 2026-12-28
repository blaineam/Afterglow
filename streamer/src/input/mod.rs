//! What the phone sends, done on this computer: controllers, keyboard, mouse.
use crate::wire::{Event, Pad};

pub mod keys;
#[cfg(target_os = "linux")]
pub mod linux;
#[cfg(target_os = "macos")]
pub mod macos;
#[cfg(windows)]
pub mod windows;

pub trait Sink: Send {
    fn event(&mut self, event: Event);
    fn pad(&mut self, pad: &Pad);
    /// The motors' strength asked for by a game since the last call: controller, low, high.
    fn rumble(&mut self) -> Option<(u8, u16, u16)> { None }
    /// Whether games see a real controller, or only the keys it is mapped to.
    fn has_pads(&self) -> bool;
}

/// Keeps what is held down, so that a lost connection leaves nothing stuck.
pub struct Held {
    pub sink: Box<dyn Sink>,
    keys: Vec<u16>,
    buttons: Vec<u8>,
    pads: [Pad; 4],
    heard: [u64; 4],
}

impl Held {
    pub fn new(sink: Box<dyn Sink>) -> Held {
        Held { sink, keys: vec![], buttons: vec![], pads: Default::default(), heard: [0; 4] }
    }

    pub fn event(&mut self, e: Event) {
        match e {
            Event::Key { usage, down } => {
                self.keys.retain(|k| *k != usage);
                if down { self.keys.push(usage) }
            }
            Event::Button { button, down } => {
                self.buttons.retain(|b| *b != button);
                if down { self.buttons.push(button) }
            }
            _ => {}
        }
        self.sink.event(e);
    }

    /// A controller's state, unless a newer one has already come.
    pub fn pad(&mut self, p: Pad, now: u64) {
        let i = p.index as usize;
        let old = self.pads[i];
        if self.heard[i] != 0 && p.sequence.wrapping_sub(old.sequence) as i32 <= 0 {
            return;
        }
        self.heard[i] = now;
        self.pads[i] = p;
        if (Pad { sequence: 0, ..old }) != (Pad { sequence: 0, ..p }) {
            self.sink.pad(&p);
        }
    }

    /// Sticks and buttons go back to rest when the phone has not been heard for half a second.
    pub fn rest(&mut self, now: u64) {
        for i in 0..4 {
            let p = self.pads[i];
            let still = Pad { index: p.index, sequence: p.sequence, connected: p.connected, ..Default::default() };
            if self.heard[i] != 0 && now.saturating_sub(self.heard[i]) > 500_000 && p != still {
                self.pads[i] = still;
                self.sink.pad(&still);
            }
        }
    }

    pub fn release(&mut self) {
        for usage in std::mem::take(&mut self.keys) {
            self.sink.event(Event::Key { usage, down: false });
        }
        for button in std::mem::take(&mut self.buttons) {
            self.sink.event(Event::Button { button, down: false });
        }
        for i in 0..4 {
            if self.heard[i] != 0 {
                self.sink.pad(&Pad { index: i as u8, ..Default::default() });
            }
        }
        self.pads = Default::default();
        self.heard = [0; 4];
    }
}

/// Input that goes nowhere: `--view-only`.
pub struct Nothing;
impl Sink for Nothing {
    fn event(&mut self, _: Event) {}
    fn pad(&mut self, _: &Pad) {}
    fn has_pads(&self) -> bool { false }
}

/// This system's own keyboard, mouse and controllers.
pub fn system() -> Box<dyn Sink> {
    #[cfg(target_os = "linux")]
    match linux::Uinput::new() {
        Ok(s) => return Box::new(s),
        Err(e) => eprintln!("No input: {e}. Your user needs write access to /dev/uinput."),
    }
    #[cfg(target_os = "macos")]
    return Box::new(macos::Events::new());
    #[cfg(windows)]
    return Box::new(windows::Send::new());
    #[allow(unreachable_code)]
    Box::new(Nothing)
}

#[cfg(test)]
pub mod tests {
    use super::*;
    use std::sync::{Arc, Mutex};

    #[derive(Clone, Default)]
    pub struct Recorder(pub Arc<Mutex<(Vec<Event>, Vec<Pad>)>>);
    impl Sink for Recorder {
        fn event(&mut self, e: Event) { self.0.lock().unwrap().0.push(e) }
        fn pad(&mut self, p: &Pad) { self.0.lock().unwrap().1.push(*p) }
        fn has_pads(&self) -> bool { true }
    }

    #[test]
    fn nothing_stays_held() {
        let r = Recorder::default();
        let mut h = Held::new(Box::new(r.clone()));
        h.event(Event::Key { usage: 26, down: true });
        h.event(Event::Button { button: 0, down: true });
        h.pad(Pad { sequence: 5, connected: true, sticks: [9, 0, 0, 0], ..Default::default() }, 1);
        h.pad(Pad { sequence: 4, connected: true, sticks: [1, 0, 0, 0], ..Default::default() }, 2);
        h.rest(100_000);
        assert_eq!(r.0.lock().unwrap().1.len(), 1, "an older state is dropped");
        h.rest(700_000);
        assert_eq!(r.0.lock().unwrap().1[1].sticks, [0; 4]);
        h.release();
        assert_eq!(r.0.lock().unwrap().0[2..], [Event::Key { usage: 26, down: false }, Event::Button { button: 0, down: false }]);
    }
}
