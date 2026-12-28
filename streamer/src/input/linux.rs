//! Linux: a keyboard, a mouse and up to four Xbox-style controllers through `/dev/uinput`.
use super::{keys, Sink};
use crate::wire::{Event, Pad};
use std::fs::{File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::OpenOptionsExt;

const EV_KEY: u16 = 1;
const EV_REL: u16 = 2;
const EV_ABS: u16 = 3;
const EV_FF: u16 = 0x15;
const EV_UINPUT: u16 = 0x0101;
const PAD_KEYS: [(u16, u16); 11] = {
    use keys::button::*;
    [(A, 0x130), (B, 0x131), (X, 0x133), (Y, 0x134), (LB, 0x136), (RB, 0x137), (BACK, 0x13a), (START, 0x13b), (GUIDE, 0x13c), (L3, 0x13d), (R3, 0x13e)]
};

struct Device {
    file: File,
    effects: [(u16, u16); 16],
}

fn io(kind: u8, n: u8, size: usize, dir: u32) -> libc::c_ulong {
    ((dir << 30) | ((size as u32) << 16) | ((kind as u32) << 8) | n as u32) as libc::c_ulong
}

impl Device {
    fn new(name: &str, product: u16, keys: &[u16], rel: &[u16], abs: &[(u16, i32, i32)], rumble: bool) -> io::Result<Device> {
        let file = OpenOptions::new().read(true).write(true).custom_flags(libc::O_NONBLOCK).open("/dev/uinput")?;
        let fd = file.as_raw_fd();
        let set = |n: u8, v: u16| -> io::Result<()> {
            if unsafe { libc::ioctl(fd, io(b'U', n, 4, 1) as _, v as libc::c_int) } < 0 { Err(io::Error::last_os_error()) } else { Ok(()) }
        };
        for (kind, code, list) in [(EV_KEY, 101u8, keys), (EV_REL, 102, rel)] {
            if !list.is_empty() { set(100, kind)? }
            for k in list { set(code, *k)? }
        }
        if !abs.is_empty() { set(100, EV_ABS)? }
        for (a, low, high) in abs {
            set(103, *a)?;
            // struct uinput_abs_setup: code, padding, then value, min, max, fuzz, flat, resolution.
            let mut b = [0u8; 28];
            b[..2].copy_from_slice(&a.to_ne_bytes());
            b[8..12].copy_from_slice(&low.to_ne_bytes());
            b[12..16].copy_from_slice(&high.to_ne_bytes());
            if unsafe { libc::ioctl(fd, io(b'U', 4, 28, 1) as _, b.as_ptr()) } < 0 { return Err(io::Error::last_os_error()) }
        }
        if rumble { set(100, EV_FF)?; set(107, 0x50)? }
        // struct uinput_setup: bus, vendor, product, version, name[80], effects.
        let mut b = [0u8; 92];
        for (i, v) in [3u16, 0x045e, product, 0x0110].iter().enumerate() { b[2 * i..2 * i + 2].copy_from_slice(&v.to_ne_bytes()) }
        b[8..8 + name.len()].copy_from_slice(name.as_bytes());
        b[88..].copy_from_slice(&(if rumble { 16u32 } else { 0 }).to_ne_bytes());
        if unsafe { libc::ioctl(fd, io(b'U', 3, 92, 1) as _, b.as_ptr()) } < 0 || unsafe { libc::ioctl(fd, io(b'U', 1, 0, 0) as _) } < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(Device { file, effects: [(0, 0); 16] })
    }

    fn write(&mut self, events: &[(u16, u16, i32)]) {
        let mut b = Vec::with_capacity((events.len() + 1) * 24);
        for (kind, code, value) in events.iter().chain(&[(0, 0, 0)]) {
            b.extend([0u8; 16]);
            b.extend(kind.to_ne_bytes());
            b.extend(code.to_ne_bytes());
            b.extend(value.to_ne_bytes());
        }
        let _ = self.file.write_all(&b);
    }

    /// A game's request to rumble: effects are uploaded, then played by number.
    fn rumble(&mut self) -> Option<(u16, u16)> {
        let mut out = None;
        let mut b = [0u8; 24];
        while matches!(self.file.read(&mut b), Ok(24)) {
            let (kind, code, value) = (u16::from_ne_bytes([b[16], b[17]]), u16::from_ne_bytes([b[18], b[19]]), i32::from_ne_bytes(b[20..].try_into().unwrap()));
            let fd = self.file.as_raw_fd();
            if kind == EV_FF && (code as usize) < 16 {
                out = Some(if value > 0 { self.effects[code as usize] } else { (0, 0) });
            } else if kind == EV_UINPUT {
                // struct uinput_ff_upload is 104 bytes, uinput_ff_erase 12; both start with the request's number.
                let size = if code == 1 { 104 } else { 12 };
                let mut u = [0u8; 104];
                u[..4].copy_from_slice(&value.to_ne_bytes());
                let (begin, end) = if code == 1 { (200, 201) } else { (202, 203) };
                unsafe {
                    libc::ioctl(fd, io(b'U', begin, size, if code == 1 { 3 } else { 3 }) as _, u.as_mut_ptr());
                    if code == 1 {
                        let id = i16::from_ne_bytes([u[10], u[11]]);
                        if u16::from_ne_bytes([u[8], u[9]]) == 0x50 && (0..16).contains(&id) {
                            self.effects[id as usize] = (u16::from_ne_bytes([u[24], u[25]]), u16::from_ne_bytes([u[26], u[27]]));
                        }
                    }
                    libc::ioctl(fd, io(b'U', end, size, 1) as _, u.as_mut_ptr());
                }
            }
        }
        out
    }
}

pub struct Uinput {
    keyboard: Device,
    mouse: Device,
    pads: [Option<Device>; 4],
}

impl Uinput {
    pub fn new() -> io::Result<Uinput> {
        let all: Vec<u16> = keys::all_linux().collect();
        Ok(Uinput {
            keyboard: Device::new("Afterglow keyboard", 1, &all, &[], &[], false)?,
            mouse: Device::new("Afterglow mouse", 2, &[0x110, 0x111, 0x112], &[0, 1, 6, 8], &[(0, 0, 65535), (1, 0, 65535)], false)?,
            pads: [None, None, None, None],
        })
    }
}

impl Sink for Uinput {
    fn event(&mut self, e: Event) {
        match e {
            Event::Key { usage, down } => if let Some(k) = keys::linux(usage) { self.keyboard.write(&[(EV_KEY, k, down as i32)]) },
            Event::Move { x, y } => self.mouse.write(&[(EV_ABS, 0, x as i32), (EV_ABS, 1, y as i32)]),
            Event::Nudge { dx, dy } => self.mouse.write(&[(EV_REL, 0, dx as i32), (EV_REL, 1, dy as i32)]),
            Event::Button { button, down } => self.mouse.write(&[(EV_KEY, 0x110 + button as u16, down as i32)]),
            Event::Wheel { dx, dy } => self.mouse.write(&[(EV_REL, 6, (dx / 120) as i32), (EV_REL, 8, (dy / 120) as i32)]),
            Event::Char(_) => {} // a kernel keyboard has keys, not letters
        }
    }

    fn pad(&mut self, p: &Pad) {
        let slot = &mut self.pads[p.index as usize];
        if !p.connected {
            *slot = None;
            return;
        }
        if slot.is_none() {
            let stick = |a| (a, -32768, 32767);
            let axes = [stick(0), stick(1), stick(3), stick(4), (2, 0, 255), (5, 0, 255), (16, -1, 1), (17, -1, 1)];
            match Device::new("Afterglow controller", 0x028e, &PAD_KEYS.map(|k| k.1), &[], &axes, true) {
                Ok(d) => *slot = Some(d),
                Err(_) => return,
            }
        }
        use keys::button::*;
        let on = |b: u16| (p.buttons & b != 0) as i32;
        let mut e: Vec<(u16, u16, i32)> = PAD_KEYS.iter().map(|(b, k)| (EV_KEY, *k, on(*b))).collect();
        // Up is negative for the kernel, positive for XInput.
        let s = p.sticks.map(|v| v as i32);
        e.extend([(EV_ABS, 0, s[0]), (EV_ABS, 1, (-s[1]).min(32767)), (EV_ABS, 3, s[2]), (EV_ABS, 4, (-s[3]).min(32767)),
                  (EV_ABS, 2, p.triggers[0] as i32), (EV_ABS, 5, p.triggers[1] as i32), (EV_ABS, 16, on(RIGHT) - on(LEFT)), (EV_ABS, 17, on(DOWN) - on(UP))]);
        slot.as_mut().unwrap().write(&e);
    }

    fn rumble(&mut self) -> Option<(u8, u16, u16)> {
        let mut out = None;
        for (i, d) in self.pads.iter_mut().enumerate() {
            if let Some((low, high)) = d.as_mut().and_then(|d| d.rumble()) { out = Some((i as u8, low, high)) }
        }
        out
    }

    fn has_pads(&self) -> bool { true }
}
