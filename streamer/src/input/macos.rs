//! macOS: keyboard and mouse through CGEvent, and the first controller played as keys, because a
//! virtual controller needs an entitlement that Apple grants one developer at a time.
use super::{keys, Sink};
use crate::wire::{Event, Pad};
use std::ffi::c_int;

extern "C" {
    fn ag_mac_may_press() -> c_int;
    fn ag_mac_press(key: u16, down: c_int);
    fn ag_mac_letter(c: u32);
    fn ag_mac_move(x: u16, y: u16);
    fn ag_mac_nudge(dx: c_int, dy: c_int);
    fn ag_mac_button(button: c_int, down: c_int);
    fn ag_mac_wheel(dx: c_int, dy: c_int);
}

struct Direct;
impl Sink for Direct {
    fn event(&mut self, e: Event) {
        unsafe {
            match e {
                Event::Key { usage, down } => if let Some(k) = keys::mac(usage) { ag_mac_press(k, down as c_int) },
                Event::Move { x, y } => ag_mac_move(x, y),
                Event::Nudge { dx, dy } => ag_mac_nudge(dx as c_int, dy as c_int),
                Event::Button { button, down } => ag_mac_button(button as c_int, down as c_int),
                Event::Wheel { dx, dy } => ag_mac_wheel(dx as c_int, dy as c_int),
                Event::Char(c) => ag_mac_letter(c as u32),
            }
        }
    }
    fn pad(&mut self, _: &Pad) {}
    fn has_pads(&self) -> bool { false }
}

pub struct Events {
    pads: keys::AsKeys,
    look: keys::Look,
}

impl Events {
    pub fn new() -> Events {
        if unsafe { ag_mac_may_press() } == 0 {
            println!("To let the phone press keys, allow Afterglow Streamer in System Settings, Privacy & Security, Accessibility, then start it again.");
        }
        Events { pads: Default::default(), look: keys::Look::new(|dx, dy| Direct.event(Event::Nudge { dx, dy })) }
    }
}

impl Default for Events {
    fn default() -> Self { Events::new() }
}

impl Sink for Events {
    fn event(&mut self, e: Event) { Direct.event(e) }
    fn pad(&mut self, p: &Pad) {
        self.pads.pad(p, &mut Direct);
        self.look.set(self.pads.look());
    }
    fn has_pads(&self) -> bool { false }
}
