//! macOS: ScreenCaptureKit and VideoToolbox, in `native/mac.m`.
use super::{Out, Source, Video, Want};
use crate::now_us;
use std::ffi::{c_char, c_int, c_void, CStr};
use std::sync::mpsc::Sender;

type VideoFn = extern "C" fn(*mut c_void, *const u8, usize, c_int, f64);
type AudioFn = extern "C" fn(*mut c_void, *const u8, usize);
type FailFn = extern "C" fn(*mut c_void, *const c_char);

extern "C" {
    fn ag_mac_open(w: c_int, h: c_int, fps: c_int, hevc: c_int, kbps: c_int, context: *mut c_void, video: VideoFn, audio: AudioFn, fail: FailFn, why: *mut c_char, room: usize) -> *mut c_void;
    fn ag_mac_key(a: *mut c_void);
    fn ag_mac_bitrate(a: *mut c_void, kbps: c_int);
    fn ag_mac_close(a: *mut c_void);
}

struct Context {
    to: Sender<Out>,
    hevc: bool,
}

extern "C" fn video(c: *mut c_void, bytes: *const u8, n: usize, key: c_int, age: f64) {
    let c = unsafe { &*(c as *const Context) };
    let bytes = unsafe { std::slice::from_raw_parts(bytes, n) }.to_vec();
    let _ = c.to.send(Out::Video(Video { bytes, key: key != 0, hevc: c.hevc, captured: now_us().saturating_sub((age * 1e6) as u64) }));
}

extern "C" fn audio(c: *mut c_void, bytes: *const u8, n: usize) {
    let c = unsafe { &*(c as *const Context) };
    let _ = c.to.send(Out::Audio(unsafe { std::slice::from_raw_parts(bytes, n) }.to_vec()));
}

extern "C" fn fail(c: *mut c_void, why: *const c_char) {
    let c = unsafe { &*(c as *const Context) };
    let _ = c.to.send(Out::Failed(unsafe { CStr::from_ptr(why) }.to_string_lossy().into()));
}

struct Mac {
    capture: *mut c_void,
    context: *mut Context,
}
// The capture object does its work on its own queue, whichever thread calls it.
unsafe impl Send for Mac {}
unsafe impl Sync for Mac {}

impl Source for Mac {
    fn key(&self) { unsafe { ag_mac_key(self.capture) } }
    fn bitrate(&self, kbps: u32) { unsafe { ag_mac_bitrate(self.capture, kbps as c_int) } }
}

impl Drop for Mac {
    fn drop(&mut self) {
        // Closing waits for the last callback, so the context can go after it.
        unsafe { ag_mac_close(self.capture); drop(Box::from_raw(self.context)) }
    }
}

pub fn open(want: Want, to: Sender<Out>) -> Result<Box<dyn Source>, String> {
    let context = Box::into_raw(Box::new(Context { to, hevc: want.hevc }));
    let mut why = [0 as c_char; 512];
    let capture = unsafe {
        ag_mac_open(want.width as c_int, want.height as c_int, want.fps as c_int, want.hevc as c_int, want.kbps as c_int,
                    context as *mut c_void, video, audio, fail, why.as_mut_ptr(), why.len())
    };
    if capture.is_null() {
        // The context is left where it is: a capture that failed late might still call back.
        return Err(unsafe { CStr::from_ptr(why.as_ptr()) }.to_string_lossy().into());
    }
    Ok(Box::new(Mac { capture, context }))
}
