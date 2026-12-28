//! Windows: Windows.Graphics.Capture (which draws the mouse pointer itself), the graphics card's
//! video processor for size and colour, and whichever H.264 or HEVC encoder Media Foundation
//! finds, the graphics card's first. Sound is WASAPI loopback.
use super::{Out, Source, Video, Want};
use crate::now_us;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering::Relaxed};
use std::sync::mpsc::{channel, RecvTimeoutError, Sender};
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;
use windows::core::{Interface, Result, GUID};
use windows::Foundation::TypedEventHandler;
use windows::Graphics::Capture::{Direct3D11CaptureFramePool, GraphicsCaptureItem, GraphicsCaptureSession};
use windows::Graphics::DirectX::Direct3D11::IDirect3DDevice;
use windows::Graphics::DirectX::DirectXPixelFormat;
use windows::Win32::Foundation::{HMODULE, POINT};
use windows::Win32::Graphics::Direct3D::{D3D_DRIVER_TYPE_HARDWARE, D3D_DRIVER_TYPE_WARP};
use windows::Win32::Graphics::Direct3D11::*;
use windows::Win32::Graphics::Dxgi::Common::*;
use windows::Win32::Graphics::Dxgi::IDXGIDevice;
use windows::Win32::Graphics::Gdi::{MonitorFromPoint, MONITOR_DEFAULTTOPRIMARY};
use windows::Win32::Media::Audio::*;
use windows::Win32::Media::MediaFoundation::*;
use windows::Win32::Media::{timeBeginPeriod, timeEndPeriod};
use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CoTaskMemFree, CLSCTX_ALL, COINIT_MULTITHREADED};
use windows::Win32::System::Performance::{QueryPerformanceCounter, QueryPerformanceFrequency};
use windows::Win32::System::Power::{SetThreadExecutionState, ES_CONTINUOUS, ES_DISPLAY_REQUIRED, ES_SYSTEM_REQUIRED};
use windows::Win32::System::Threading::{GetCurrentThread, SetThreadPriority, THREAD_PRIORITY_HIGHEST};
use windows::Win32::System::Variant::VARIANT;
use windows::Win32::System::WinRT::Direct3D11::{CreateDirect3D11DeviceFromDXGIDevice, IDirect3DDxgiInterfaceAccess};
use windows::Win32::System::WinRT::Graphics::Capture::IGraphicsCaptureItemInterop;

struct Control {
    key: AtomicBool,
    kbps: AtomicU32,
    stop: AtomicBool,
}

struct Screen {
    control: Arc<Control>,
    threads: Vec<std::thread::JoinHandle<()>>,
}

impl Source for Screen {
    fn key(&self) { self.control.key.store(true, Relaxed) }
    fn bitrate(&self, kbps: u32) { self.control.kbps.store(kbps, Relaxed) }
}

impl Drop for Screen {
    fn drop(&mut self) {
        self.control.stop.store(true, Relaxed);
        for t in self.threads.drain(..) { let _ = t.join(); }
    }
}

pub fn open(want: Want, to: Sender<Out>) -> std::result::Result<Box<dyn Source>, String> {
    let control = Arc::new(Control { key: AtomicBool::new(true), kbps: AtomicU32::new(want.kbps), stop: AtomicBool::new(false) });
    let (tell, told) = channel();
    let (c, t) = (control.clone(), to.clone());
    let picture = std::thread::spawn(move || {
        if let Err(e) = capture(want, &c, &t, &tell) {
            let _ = tell.send(Err(e.to_string()));
            if !c.stop.load(Relaxed) { let _ = t.send(Out::Failed(e.message())); }
        }
    });
    match told.recv_timeout(Duration::from_secs(20)) {
        Ok(Ok(what)) => crate::say(&format!("Encoding with {what}.")),
        Ok(Err(e)) => return Err(e),
        Err(_) => return Err("the screen capture didn't start".into()),
    }
    let c = control.clone();
    let sound = std::thread::spawn(move || if let Err(e) = listen(&c, &to) { crate::say(&format!("No sound: {}", e.message())) });
    Ok(Box::new(Screen { control, threads: vec![picture, sound] }))
}

/// Media Foundation and COM objects here are free-threaded; the bindings just don't say so.
struct Free<T>(T);
unsafe impl<T> Send for Free<T> {}

fn capture(want: Want, control: &Control, to: &Sender<Out>, ready: &Sender<std::result::Result<String, String>>) -> Result<()> {
    unsafe {
        let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
        MFStartup(MF_VERSION, MFSTARTUP_LITE)?;
        timeBeginPeriod(1);
        let _ = SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_HIGHEST);
        // Someone is watching, though nobody may be at the keyboard: no sleep and no dark screen.
        SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED | ES_DISPLAY_REQUIRED);
        let r = capture_inner(want, control, to, ready);
        SetThreadExecutionState(ES_CONTINUOUS);
        timeEndPeriod(1);
        r
    }
}

unsafe fn device() -> Result<(ID3D11Device, ID3D11DeviceContext)> {
    let mut last = Ok(());
    for kind in [D3D_DRIVER_TYPE_HARDWARE, D3D_DRIVER_TYPE_WARP] {
        let (mut d, mut c) = (None, None);
        last = D3D11CreateDevice(None, kind, HMODULE::default(), D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT, None, D3D11_SDK_VERSION, Some(&mut d), None, Some(&mut c));
        if let (Some(d), Some(c)) = (d, c) {
            let _ = c.cast::<ID3D11Multithread>()?.SetMultithreadProtected(true);
            return Ok((d, c));
        }
    }
    last?;
    unreachable!()
}

unsafe fn capture_inner(want: Want, control: &Control, to: &Sender<Out>, ready: &Sender<std::result::Result<String, String>>) -> Result<()> {
    let (device, context) = device()?;
    let interop = windows::core::factory::<GraphicsCaptureItem, IGraphicsCaptureItemInterop>()?;
    let item: GraphicsCaptureItem = interop.CreateForMonitor(MonitorFromPoint(POINT::default(), MONITOR_DEFAULTTOPRIMARY))?;
    let winrt: IDirect3DDevice = CreateDirect3D11DeviceFromDXGIDevice(&device.cast::<IDXGIDevice>()?)?.cast()?;
    let mut size = item.Size()?;
    let pool = Direct3D11CaptureFramePool::CreateFreeThreaded(&winrt, DirectXPixelFormat::B8G8R8A8UIntNormalized, 2, size)?;
    let session: GraphicsCaptureSession = pool.CreateCaptureSession(&item)?;
    let _ = session.SetIsBorderRequired(false);
    let _ = session.SetMinUpdateInterval(windows::Foundation::TimeSpan { Duration: 10_000 });
    let (tell, frames) = channel::<()>();
    let tell = Mutex::new(tell);
    pool.FrameArrived(&TypedEventHandler::new(move |_, _| { let _ = tell.lock().unwrap().send(()); Ok(()) }))?;

    let (w, h) = super::fit(size.Width as u32, size.Height as u32, want.width, want.height);
    // A machine with no graphics card, or a virtual one, has no video processor.
    let mut scaler = match Scaler::new(&device, &context, w, h) { Ok(s) => Shrink::Card(s), Err(_) => Shrink::Processor(Plain::new(&device, &context, w, h)) };
    let mut encoder = Encoder::new(&device, &context, w, h, want, to.clone())?;
    let _ = ready.send(Ok(encoder.name.clone()));
    session.StartCapture()?;

    let least = 1_000_000 / want.fps as u64;
    let (mut next, mut kbps, mut slot, mut any) = (0u64, want.kbps, 0usize, false);
    while !control.stop.load(Relaxed) {
        let asked = control.kbps.load(Relaxed);
        if asked != kbps { kbps = asked; encoder.bitrate(kbps); }
        match frames.recv_timeout(Duration::from_millis(15)) {
            Ok(()) => {}
            Err(RecvTimeoutError::Timeout) => {
                // A still screen sends nothing by itself, so the last picture goes again.
                if any && control.key.swap(false, Relaxed) { encoder.encode(scaler.image(slot), now_us(), true)?; }
                continue;
            }
            Err(RecvTimeoutError::Disconnected) => break,
        }
        // Only the newest picture matters.
        let mut newest = None;
        while let Ok(f) = pool.TryGetNextFrame() { newest = Some(f) }
        let Some(frame) = newest else { continue };
        let now_size = frame.ContentSize()?;
        if now_size != size {
            // The resolution changed, as when a game goes full screen: the output keeps its size.
            size = now_size;
            drop(frame);
            pool.Recreate(&winrt, DirectXPixelFormat::B8G8R8A8UIntNormalized, 2, size)?;
            continue;
        }
        let now = now_us();
        if now + 1_500 < next { continue }
        next = (next + least).max(now);
        let captured = now.saturating_sub(age_us(frame.SystemRelativeTime()?.Duration));
        let texture: ID3D11Texture2D = frame.Surface()?.cast::<IDirect3DDxgiInterfaceAccess>()?.GetInterface()?;
        slot = (slot + 1) % SLOTS;
        match &mut scaler {
            Shrink::Card(s) => s.run(&texture, size.Width as u32, size.Height as u32, slot)?,
            Shrink::Processor(s) => s.run(&texture, size.Width as u32, size.Height as u32)?,
        }
        any = true;
        encoder.encode(scaler.image(slot), captured, control.key.swap(false, Relaxed))?;
    }
    let _ = session.Close();
    let _ = pool.Close();
    Ok(())
}

/// How long ago a time on the performance counter, in 100 ns, was.
fn age_us(then: i64) -> u64 {
    let (mut c, mut f) = (0i64, 1i64);
    unsafe { let _ = QueryPerformanceCounter(&mut c); let _ = QueryPerformanceFrequency(&mut f); }
    ((c as i128 * 10_000_000 / f as i128 - then as i128) / 10).clamp(0, 1_000_000) as u64
}

/// More pictures than an encoder holds at once.
const SLOTS: usize = 8;

enum Shrink {
    Card(Scaler),
    Processor(Plain),
}

#[derive(Clone, Copy)]
enum Image<'a> {
    Texture(&'a ID3D11Texture2D),
    Bytes(&'a [u8]),
}

impl Shrink {
    fn image(&self, slot: usize) -> Image<'_> {
        match self { Shrink::Card(s) => Image::Texture(&s.out[slot]), Shrink::Processor(p) => Image::Bytes(&p.out) }
    }
}

/// The same on the processor: slow, but it needs nothing of the graphics card.
struct Plain {
    device: ID3D11Device,
    context: ID3D11DeviceContext,
    staging: Option<(u32, u32, ID3D11Texture2D)>,
    out: Vec<u8>,
    w: usize,
    h: usize,
}

impl Plain {
    fn new(device: &ID3D11Device, context: &ID3D11DeviceContext, w: u32, h: u32) -> Plain {
        let (w, h) = (w as usize, h as usize);
        Plain { device: device.clone(), context: context.clone(), staging: None, out: vec![128; w * h * 3 / 2], w, h }
    }

    unsafe fn run(&mut self, from: &ID3D11Texture2D, w: u32, h: u32) -> Result<()> {
        if self.staging.as_ref().is_none_or(|s| (s.0, s.1) != (w, h)) {
            let mut t = None;
            self.device.CreateTexture2D(&D3D11_TEXTURE2D_DESC {
                Width: w, Height: h, MipLevels: 1, ArraySize: 1, Format: DXGI_FORMAT_B8G8R8A8_UNORM, SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
                Usage: D3D11_USAGE_STAGING, BindFlags: 0, CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32, MiscFlags: 0,
            }, None, Some(&mut t))?;
            self.staging = Some((w, h, t.unwrap()));
        }
        let staging = &self.staging.as_ref().unwrap().2;
        self.context.CopyResource(staging, from);
        let mut m = D3D11_MAPPED_SUBRESOURCE::default();
        self.context.Map(staging, 0, D3D11_MAP_READ, 0, Some(&mut m))?;
        let pixels = std::slice::from_raw_parts(m.pData as *const u8, m.RowPitch as usize * h as usize);
        super::nv12(pixels, m.RowPitch as usize, w as usize, h as usize, &mut self.out, self.w, self.h);
        self.context.Unmap(staging, 0);
        Ok(())
    }
}

/// The screen's BGRA to the encoder's NV12 at its size, on the graphics card.
struct Scaler {
    device: ID3D11VideoDevice,
    context: ID3D11VideoContext,
    processor: Mutex<Option<(u32, u32, ID3D11VideoProcessorEnumerator, ID3D11VideoProcessor)>>,
    out: Vec<ID3D11Texture2D>,
    w: u32,
    h: u32,
}

impl Scaler {
    unsafe fn new(device: &ID3D11Device, context: &ID3D11DeviceContext, w: u32, h: u32) -> Result<Scaler> {
        let description = D3D11_TEXTURE2D_DESC {
            Width: w, Height: h, MipLevels: 1, ArraySize: 1, Format: DXGI_FORMAT_NV12, SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
            Usage: D3D11_USAGE_DEFAULT, BindFlags: D3D11_BIND_RENDER_TARGET.0 as u32, CPUAccessFlags: 0, MiscFlags: 0,
        };
        let out = (0..SLOTS).map(|_| { let mut t = None; device.CreateTexture2D(&description, None, Some(&mut t))?; Ok(t.unwrap()) }).collect::<Result<_>>()?;
        Ok(Scaler { device: device.cast()?, context: context.cast()?, processor: Mutex::new(None), out, w, h })
    }

    unsafe fn run(&self, from: &ID3D11Texture2D, w: u32, h: u32, slot: usize) -> Result<()> {
        let mut p = self.processor.lock().unwrap();
        if p.as_ref().is_none_or(|p| (p.0, p.1) != (w, h)) {
            let rate = DXGI_RATIONAL { Numerator: 60, Denominator: 1 };
            let e = self.device.CreateVideoProcessorEnumerator(&D3D11_VIDEO_PROCESSOR_CONTENT_DESC {
                InputFrameFormat: D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE, InputFrameRate: rate, InputWidth: w, InputHeight: h,
                OutputFrameRate: rate, OutputWidth: self.w, OutputHeight: self.h, Usage: D3D11_VIDEO_USAGE_OPTIMAL_SPEED,
            })?;
            let v = self.device.CreateVideoProcessor(&e, 0)?;
            // Full-range RGB in, BT.709 video range out.
            self.context.VideoProcessorSetStreamColorSpace(&v, 0, &D3D11_VIDEO_PROCESSOR_COLOR_SPACE { _bitfield: 0 });
            self.context.VideoProcessorSetOutputColorSpace(&v, &D3D11_VIDEO_PROCESSOR_COLOR_SPACE { _bitfield: 1 << 2 | 1 << 4 });
            self.context.VideoProcessorSetStreamAutoProcessingMode(&v, 0, false);
            *p = Some((w, h, e, v));
        }
        let (_, _, e, v) = p.as_ref().unwrap();
        let mut input = None;
        self.device.CreateVideoProcessorInputView(from, e, &D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC {
            FourCC: 0, ViewDimension: D3D11_VPIV_DIMENSION_TEXTURE2D, Anonymous: Default::default(),
        }, Some(&mut input))?;
        let mut output = None;
        self.device.CreateVideoProcessorOutputView(&self.out[slot], e, &D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC {
            ViewDimension: D3D11_VPOV_DIMENSION_TEXTURE2D, Anonymous: Default::default(),
        }, Some(&mut output))?;
        let mut stream = D3D11_VIDEO_PROCESSOR_STREAM { Enable: true.into(), pInputSurface: std::mem::ManuallyDrop::new(input), ..Default::default() };
        let r = self.context.VideoProcessorBlt(v, output.as_ref().unwrap(), 0, std::slice::from_ref(&stream));
        std::mem::ManuallyDrop::drop(&mut stream.pInputSurface);
        r
    }
}

struct Encoder {
    name: String,
    transform: IMFTransform,
    settings: Option<ICodecAPI>,
    /// For the graphics card's encoders, which say when they can take a picture.
    credit: Option<Arc<(Mutex<(u32, bool)>, Condvar)>>,
    /// For Microsoft's own, which takes pictures from ordinary memory.
    copy: Option<(ID3D11DeviceContext, ID3D11Texture2D)>,
    to: Sender<Out>,
    hevc: bool,
    w: u32,
    h: u32,
    last: i64,
}

unsafe fn found(hevc: bool, hardware: bool) -> Vec<IMFActivate> {
    let input = MFT_REGISTER_TYPE_INFO { guidMajorType: MFMediaType_Video, guidSubtype: MFVideoFormat_NV12 };
    let output = MFT_REGISTER_TYPE_INFO { guidMajorType: MFMediaType_Video, guidSubtype: if hevc { MFVideoFormat_HEVC } else { MFVideoFormat_H264 } };
    let flags = if hardware { MFT_ENUM_FLAG_HARDWARE } else { MFT_ENUM_FLAG_SYNCMFT } | MFT_ENUM_FLAG_SORTANDFILTER;
    let (mut list, mut n) = (std::ptr::null_mut(), 0);
    if MFTEnumEx(MFT_CATEGORY_VIDEO_ENCODER, flags, Some(&input), Some(&output), &mut list, &mut n).is_err() || list.is_null() { return vec![] }
    let out = std::slice::from_raw_parts_mut(list, n as usize).iter_mut().filter_map(|a| a.take()).collect();
    CoTaskMemFree(Some(list as *const _));
    out
}

impl Encoder {
    unsafe fn new(device: &ID3D11Device, context: &ID3D11DeviceContext, w: u32, h: u32, want: Want, to: Sender<Out>) -> Result<Encoder> {
        let mut choices = vec![];
        if want.hevc { choices.push((true, true)) }
        choices.extend([(false, true), (false, false)]);
        let mut last = windows::core::Error::new(MF_E_TOPO_CODEC_NOT_FOUND, "no video encoder on this computer");
        for (hevc, hardware) in choices {
            for a in found(hevc, hardware) {
                match Encoder::start(&a, device, context, w, h, Want { hevc, ..want }, hardware, to.clone()) {
                    Ok(e) => return Ok(e),
                    Err(e) => last = e,
                }
            }
        }
        Err(last)
    }

    #[allow(clippy::too_many_arguments)]
    unsafe fn start(a: &IMFActivate, device: &ID3D11Device, context: &ID3D11DeviceContext, w: u32, h: u32, want: Want, hardware: bool, to: Sender<Out>) -> Result<Encoder> {
        let mut name = [0u16; 128];
        let mut length = 0;
        let _ = a.GetString(&MFT_FRIENDLY_NAME_Attribute, &mut name, Some(&mut length));
        let name = String::from_utf16_lossy(&name[..length as usize]) + if hardware { ", on the graphics card" } else { "" };
        let transform: IMFTransform = a.ActivateObject()?;
        if hardware {
            transform.GetAttributes()?.SetUINT32(&MF_TRANSFORM_ASYNC_UNLOCK, 1)?;
            let (mut token, mut manager) = (0, None);
            MFCreateDXGIDeviceManager(&mut token, &mut manager)?;
            let manager: IMFDXGIDeviceManager = manager.unwrap();
            manager.ResetDevice(device, token)?;
            transform.ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER, manager.as_raw() as usize)?;
        }
        let settings: Option<ICodecAPI> = transform.cast().ok();
        let set = |what: &GUID, value: VARIANT| if let Some(s) = &settings { let _ = s.SetValue(what, &value); };
        set(&CODECAPI_AVLowLatencyMode, VARIANT::from(true));
        set(&CODECAPI_AVEncCommonRateControlMode, VARIANT::from(eAVEncCommonRateControlMode_CBR.0 as u32));
        set(&CODECAPI_AVEncCommonMeanBitRate, VARIANT::from(want.kbps * 1000));
        set(&CODECAPI_AVEncMPVDefaultBPictureCount, VARIANT::from(0u32));
        set(&CODECAPI_AVEncMPVGOPSize, VARIANT::from(u32::MAX >> 1));
        let kind = |format: &GUID| -> Result<IMFMediaType> {
            let t = MFCreateMediaType()?;
            t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
            t.SetGUID(&MF_MT_SUBTYPE, format)?;
            t.SetUINT64(&MF_MT_FRAME_SIZE, (w as u64) << 32 | h as u64)?;
            t.SetUINT64(&MF_MT_FRAME_RATE, (want.fps as u64) << 32 | 1)?;
            t.SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, 1 << 32 | 1)?;
            t.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
            t.SetUINT32(&MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235.0 as u32)?;
            t.SetUINT32(&MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709.0 as u32)?;
            Ok(t)
        };
        let out = kind(if want.hevc { &MFVideoFormat_HEVC } else { &MFVideoFormat_H264 })?;
        out.SetUINT32(&MF_MT_AVG_BITRATE, want.kbps * 1000)?;
        out.SetUINT32(&MF_MT_MPEG2_PROFILE, if want.hevc { eAVEncH265VProfile_Main_420_8.0 } else { eAVEncH264VProfile_High.0 } as u32)?;
        transform.SetOutputType(0, &out, 0)?;
        transform.SetInputType(0, &kind(&MFVideoFormat_NV12)?, 0)?;
        transform.ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0)?;
        transform.ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0)?;
        let mut e = Encoder { name, transform, settings, credit: None, copy: None, to, hevc: want.hevc, w, h, last: 0 };
        if hardware {
            let credit = Arc::new((Mutex::new((0u32, false)), Condvar::new()));
            let events = Free(e.transform.cast::<IMFMediaEventGenerator>()?);
            let (transform, to, c, hevc) = (Free(e.transform.clone()), e.to.clone(), credit.clone(), want.hevc);
            std::thread::spawn(move || {
                let (events, transform) = (events, transform);
                let _ = SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_HIGHEST);
                while let Ok(event) = events.0.GetEvent(MF_EVENT_FLAG_NONE) {
                    match event.GetType().map(|t| MF_EVENT_TYPE(t as i32)) {
                        Ok(t) if t == METransformNeedInput => { c.0.lock().unwrap().0 += 1; c.1.notify_one(); }
                        Ok(t) if t == METransformHaveOutput => { if let Ok(Some(v)) = take(&transform.0, hevc) { let _ = to.send(Out::Video(v)); } }
                        Ok(t) if t == METransformDrainComplete => break,
                        Err(_) => break,
                        _ => {}
                    }
                }
                c.0.lock().unwrap().1 = true;
                c.1.notify_one();
            });
            e.credit = Some(credit);
        } else {
            let mut t = None;
            device.CreateTexture2D(&D3D11_TEXTURE2D_DESC {
                Width: w, Height: h, MipLevels: 1, ArraySize: 1, Format: DXGI_FORMAT_NV12, SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
                Usage: D3D11_USAGE_STAGING, BindFlags: 0, CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32, MiscFlags: 0,
            }, None, Some(&mut t))?;
            e.copy = Some((context.clone(), t.unwrap()));
        }
        Ok(e)
    }

    fn bitrate(&self, kbps: u32) {
        if let Some(s) = &self.settings { unsafe { let _ = s.SetValue(&CODECAPI_AVEncCommonMeanBitRate, &VARIANT::from(kbps * 1000)); } }
    }

    unsafe fn encode(&mut self, image: Image, captured: u64, key: bool) -> Result<()> {
        if let Some(c) = &self.credit {
            let (mut n, _) = c.1.wait_timeout_while(c.0.lock().unwrap(), Duration::from_millis(100), |n| n.0 == 0 && !n.1).unwrap();
            if n.1 { return Err(windows::core::Error::new(MF_E_SHUTDOWN, "the video encoder stopped")) }
            if n.0 == 0 { return Ok(()) } // too busy for this one
            n.0 -= 1;
        }
        if key { if let Some(s) = &self.settings { let _ = s.SetValue(&CODECAPI_AVEncVideoForceKeyFrame, &VARIANT::from(1u32)); } }
        // The sample's time carries the moment of capture through the encoder; it must grow.
        self.last = (captured as i64 * 10).max(self.last + 10);
        let sample = MFCreateSample()?;
        sample.SetSampleTime(self.last)?;
        sample.SetSampleDuration(10_000_000 / 60)?;
        match (image, &self.copy) {
            (Image::Texture(t), None) => sample.AddBuffer(&MFCreateDXGISurfaceBuffer(&ID3D11Texture2D::IID, t, 0, false)?)?,
            (Image::Bytes(b), _) => {
                let buffer = MFCreateMemoryBuffer(b.len() as u32)?;
                let mut to = std::ptr::null_mut();
                buffer.Lock(&mut to, None, None)?;
                std::ptr::copy_nonoverlapping(b.as_ptr(), to, b.len());
                buffer.Unlock()?;
                buffer.SetCurrentLength(b.len() as u32)?;
                sample.AddBuffer(&buffer)?;
            }
            (Image::Texture(image), Some((context, staging))) => {
                context.CopyResource(staging, image);
                let (w, h) = (self.w as usize, self.h as usize);
                let buffer = MFCreateMemoryBuffer((w * h * 3 / 2) as u32)?;
                let mut to = std::ptr::null_mut();
                buffer.Lock(&mut to, None, None)?;
                let mut m = D3D11_MAPPED_SUBRESOURCE::default();
                context.Map(staging, 0, D3D11_MAP_READ, 0, Some(&mut m))?;
                for y in 0..h * 3 / 2 {
                    std::ptr::copy_nonoverlapping((m.pData as *const u8).add(y * m.RowPitch as usize), to.add(y * w), w);
                }
                context.Unmap(staging, 0);
                buffer.Unlock()?;
                buffer.SetCurrentLength((w * h * 3 / 2) as u32)?;
                sample.AddBuffer(&buffer)?;
            }
        }
        self.transform.ProcessInput(0, &sample, 0)?;
        if self.credit.is_none() {
            while let Some(v) = take(&self.transform, self.hevc)? { let _ = self.to.send(Out::Video(v)); }
        }
        Ok(())
    }
}

impl Drop for Encoder {
    fn drop(&mut self) {
        unsafe {
            let _ = self.transform.ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0);
            let _ = self.transform.ProcessMessage(MFT_MESSAGE_COMMAND_DRAIN, 0);
            if let Ok(s) = self.transform.cast::<IMFShutdown>() { let _ = s.Shutdown(); }
        }
    }
}

/// One encoded frame out of the encoder, or none yet.
unsafe fn take(transform: &IMFTransform, hevc: bool) -> Result<Option<Video>> {
    let info = transform.GetOutputStreamInfo(0)?;
    let mut sample = None;
    if info.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES.0 | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES.0) as u32 == 0 {
        let s = MFCreateSample()?;
        s.AddBuffer(&MFCreateMemoryBuffer(info.cbSize.max(1 << 20))?)?;
        sample = Some(s);
    }
    let mut out = [MFT_OUTPUT_DATA_BUFFER { dwStreamID: 0, pSample: std::mem::ManuallyDrop::new(sample), dwStatus: 0, pEvents: Default::default() }];
    let mut status = 0;
    let r = transform.ProcessOutput(0, &mut out, &mut status);
    let sample = std::mem::ManuallyDrop::take(&mut out[0].pSample);
    std::mem::ManuallyDrop::drop(&mut out[0].pEvents);
    match r {
        Err(e) if e.code() == MF_E_TRANSFORM_NEED_MORE_INPUT => return Ok(None),
        Err(e) if e.code() == MF_E_TRANSFORM_STREAM_CHANGE => {
            transform.SetOutputType(0, &transform.GetOutputAvailableType(0, 0)?, 0)?;
            return Ok(None);
        }
        r => r?,
    }
    let Some(sample) = sample else { return Ok(None) };
    let buffer = sample.ConvertToContiguousBuffer()?;
    let (mut p, mut n) = (std::ptr::null_mut(), 0);
    buffer.Lock(&mut p, None, Some(&mut n))?;
    let mut bytes = std::slice::from_raw_parts(p, n as usize).to_vec();
    buffer.Unlock()?;
    let (key, sets) = super::looks(&bytes, hevc);
    if key && !sets {
        // Some encoders give the parameter sets only once, on the side.
        let mut header = vec![0u8; 1024];
        let mut length = 0;
        if transform.GetOutputCurrentType(0)?.GetBlob(&MF_MT_MPEG_SEQUENCE_HEADER, &mut header, Some(&mut length)).is_ok() {
            header.truncate(length as usize);
            header.append(&mut bytes);
            bytes = header;
        }
    }
    Ok((!bytes.is_empty()).then_some(Video { bytes, key, hevc, captured: (sample.GetSampleTime()? / 10) as u64 }))
}

/// What the speakers play, every five milliseconds.
fn listen(control: &Control, to: &Sender<Out>) -> Result<()> {
    unsafe {
        let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
        while !control.stop.load(Relaxed) {
            let list: IMMDeviceEnumerator = CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL)?;
            let client: IAudioClient = list.GetDefaultAudioEndpoint(eRender, eConsole)?.Activate(CLSCTX_ALL, None)?;
            let format = WAVEFORMATEX { wFormatTag: WAVE_FORMAT_PCM as u16, nChannels: 2, nSamplesPerSec: 48_000, nAvgBytesPerSec: 192_000, nBlockAlign: 4, wBitsPerSample: 16, cbSize: 0 };
            client.Initialize(AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_LOOPBACK | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY, 1_000_000, 0, &format, None)?;
            let reader: IAudioCaptureClient = client.GetService()?;
            client.Start()?;
            // Until the default device changes, which fails the reads; then again on the new one.
            while !control.stop.load(Relaxed) {
                std::thread::sleep(Duration::from_millis(5));
                let Ok(mut waiting) = reader.GetNextPacketSize() else { break };
                while waiting > 0 {
                    let (mut p, mut frames, mut flags) = (std::ptr::null_mut(), 0, 0);
                    if reader.GetBuffer(&mut p, &mut frames, &mut flags, None, None).is_err() { break }
                    let n = frames as usize * 4;
                    let bytes = if flags & AUDCLNT_BUFFERFLAGS_SILENT.0 as u32 != 0 { vec![0; n] } else { std::slice::from_raw_parts(p, n).to_vec() };
                    let _ = reader.ReleaseBuffer(frames);
                    if to.send(Out::Audio(bytes)).is_err() { return Ok(()) }
                    waiting = reader.GetNextPacketSize().unwrap_or(0);
                }
            }
            let _ = client.Stop();
            std::thread::sleep(Duration::from_millis(200));
        }
    }
    Ok(())
}
