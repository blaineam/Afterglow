//! Windows: keyboard and mouse through SendInput; controllers through ViGEmBus when it is
//! installed, and otherwise the first controller played as keys.
use super::{keys, Sink};
use crate::wire::{Event, Pad};
use std::sync::{Arc, Mutex};
use vigem_client::{Client, TargetId, XButtons, XGamepad, Xbox360Wired};
use windows::Win32::UI::Input::KeyboardAndMouse::*;

struct Direct;

fn mouse(dx: i32, dy: i32, data: i32, flags: MOUSE_EVENT_FLAGS) -> INPUT {
    INPUT { r#type: INPUT_MOUSE, Anonymous: INPUT_0 { mi: MOUSEINPUT { dx, dy, mouseData: data as u32, dwFlags: flags, time: 0, dwExtraInfo: 0 } } }
}

fn key(scan: u16, flags: KEYBD_EVENT_FLAGS) -> INPUT {
    INPUT { r#type: INPUT_KEYBOARD, Anonymous: INPUT_0 { ki: KEYBDINPUT { wVk: VIRTUAL_KEY(0), wScan: scan, dwFlags: flags, time: 0, dwExtraInfo: 0 } } }
}

impl Sink for Direct {
    fn event(&mut self, e: Event) {
        let up = |down: bool| if down { KEYBD_EVENT_FLAGS(0) } else { KEYEVENTF_KEYUP };
        let list = match e {
            Event::Key { usage, down } => {
                let Some(code) = keys::windows(usage) else { return };
                let extended = if code > 0xff { KEYEVENTF_EXTENDEDKEY } else { KEYBD_EVENT_FLAGS(0) };
                vec![key(code & 0xff, KEYEVENTF_SCANCODE | extended | up(down))]
            }
            Event::Move { x, y } => vec![mouse(x as i32, y as i32, 0, MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE)],
            Event::Nudge { dx, dy } => vec![mouse(dx as i32, dy as i32, 0, MOUSEEVENTF_MOVE)],
            Event::Button { button, down } => {
                let flags = [(MOUSEEVENTF_LEFTUP, MOUSEEVENTF_LEFTDOWN), (MOUSEEVENTF_RIGHTUP, MOUSEEVENTF_RIGHTDOWN), (MOUSEEVENTF_MIDDLEUP, MOUSEEVENTF_MIDDLEDOWN)][button as usize];
                vec![mouse(0, 0, 0, if down { flags.1 } else { flags.0 })]
            }
            Event::Wheel { dx, dy } => {
                let mut v = vec![];
                if dy != 0 { v.push(mouse(0, 0, dy as i32, MOUSEEVENTF_WHEEL)) }
                if dx != 0 { v.push(mouse(0, 0, dx as i32, MOUSEEVENTF_HWHEEL)) }
                v
            }
            Event::Char(c) => c.encode_utf16(&mut [0; 2]).iter().flat_map(|u| [key(*u, KEYEVENTF_UNICODE), key(*u, KEYEVENTF_UNICODE | KEYEVENTF_KEYUP)]).collect(),
        };
        unsafe { SendInput(&list, std::mem::size_of::<INPUT>() as i32) };
    }
    fn pad(&mut self, _: &Pad) {}
    fn has_pads(&self) -> bool { false }
}

type Rumble = Arc<Mutex<Option<(u8, u16, u16)>>>;

pub struct Send {
    bus: Option<Client>,
    pads: [Option<Xbox360Wired<Client>>; 4],
    rumble: Rumble,
    as_keys: keys::AsKeys,
    look: keys::Look,
}

impl Send {
    pub fn new() -> Send {
        let bus = Client::connect().ok();
        if bus.is_none() {
            println!("The phone's controller will press keys: W A S D, arrows, Space, Escape, Q, E, R, F, and the mouse.\nInstall ViGEmBus for games to see a real controller.");
        }
        Send {
            bus, pads: [None, None, None, None], rumble: Default::default(), as_keys: Default::default(),
            look: keys::Look::new(|dx, dy| Direct.event(Event::Nudge { dx, dy })),
        }
    }

    fn plug(&self, index: u8) -> Option<Xbox360Wired<Client>> {
        let mut t = Xbox360Wired::new(self.bus.as_ref()?.try_clone().ok()?, TargetId::XBOX360_WIRED);
        t.plugin().ok()?;
        t.wait_ready().ok()?;
        if let Ok(n) = t.request_notification() {
            let r = self.rumble.clone();
            n.spawn_thread(move |_, d| *r.lock().unwrap() = Some((index, d.large_motor as u16 * 257, d.small_motor as u16 * 257)));
        }
        Some(t)
    }
}

impl Default for Send {
    fn default() -> Self { Send::new() }
}

impl Sink for Send {
    fn event(&mut self, e: Event) { Direct.event(e) }

    fn pad(&mut self, p: &Pad) {
        if self.bus.is_none() {
            self.as_keys.pad(p, &mut Direct);
            self.look.set(self.as_keys.look());
            return;
        }
        let i = p.index as usize;
        if !p.connected {
            self.pads[i] = None;
            return;
        }
        if self.pads[i].is_none() { self.pads[i] = self.plug(p.index) }
        if let Some(t) = &mut self.pads[i] {
            let _ = t.update(&XGamepad {
                buttons: XButtons { raw: p.buttons }, left_trigger: p.triggers[0], right_trigger: p.triggers[1],
                thumb_lx: p.sticks[0], thumb_ly: p.sticks[1], thumb_rx: p.sticks[2], thumb_ry: p.sticks[3],
            });
        }
    }

    fn rumble(&mut self) -> Option<(u8, u16, u16)> { self.rumble.lock().unwrap().take() }
    fn has_pads(&self) -> bool { self.bus.is_some() }
}
