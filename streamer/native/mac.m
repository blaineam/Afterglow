// The Mac's screen and sound through ScreenCaptureKit, encoded by VideoToolbox, and input
// through CGEvent. Called from src/source/macos.rs and src/input/macos.rs.
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreMedia/CoreMedia.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <VideoToolbox/VideoToolbox.h>

typedef void (*video_fn)(void *context, const uint8_t *bytes, size_t length, int key, double age);
typedef void (*audio_fn)(void *context, const uint8_t *bytes, size_t length);
typedef void (*fail_fn)(void *context, const char *why);

@interface AGCapture : NSObject <SCStreamOutput, SCStreamDelegate>
@property void *context;
@property video_fn video;
@property audio_fn audio;
@property fail_fn fail;
@property SCStream *stream;
@property dispatch_queue_t queue;
@property BOOL hevc;
@end

@implementation AGCapture {
    VTCompressionSessionRef _session;
    CVPixelBufferRef _last;
    BOOL _keyNext;
    BOOL _closed;
}

static void set(VTCompressionSessionRef s, CFStringRef key, id value) { VTSessionSetProperty(s, key, (__bridge CFTypeRef)value); }

- (NSString *)startEncoderWidth:(int)w height:(int)h fps:(int)fps kbps:(int)kbps {
    CMVideoCodecType codec = self.hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264;
    NSDictionary *low = @{(id)kVTVideoEncoderSpecification_EnableLowLatencyRateControl: @YES};
    OSStatus e = VTCompressionSessionCreate(NULL, w, h, codec, (__bridge CFDictionaryRef)low, NULL, NULL, NULL, NULL, &_session);
    if (e) e = VTCompressionSessionCreate(NULL, w, h, codec, NULL, NULL, NULL, NULL, NULL, &_session);
    if (e) return [NSString stringWithFormat:@"the video encoder didn't start (%d)", (int)e];
    set(_session, kVTCompressionPropertyKey_RealTime, @YES);
    set(_session, kVTCompressionPropertyKey_AllowFrameReordering, @NO);
    set(_session, kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, @YES);
    set(_session, kVTCompressionPropertyKey_ProfileLevel, (__bridge id)(self.hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel));
    set(_session, kVTCompressionPropertyKey_ExpectedFrameRate, @(fps));
    set(_session, kVTCompressionPropertyKey_MaxKeyFrameInterval, @(1000000));
    set(_session, kVTCompressionPropertyKey_AverageBitRate, @(kbps * 1000));
    set(_session, kVTCompressionPropertyKey_ColorPrimaries, (__bridge id)kCVImageBufferColorPrimaries_ITU_R_709_2);
    set(_session, kVTCompressionPropertyKey_TransferFunction, (__bridge id)kCVImageBufferTransferFunction_ITU_R_709_2);
    set(_session, kVTCompressionPropertyKey_YCbCrMatrix, (__bridge id)kCVImageBufferYCbCrMatrix_ITU_R_709_2);
    VTCompressionSessionPrepareToEncodeFrames(_session);
    return nil;
}

- (void)encode:(CVPixelBufferRef)image at:(CMTime)time {
    if (_closed || !_session) return;
    NSDictionary *options = _keyNext ? @{(id)kVTEncodeFrameOptionKey_ForceKeyFrame: @YES} : nil;
    _keyNext = NO;
    __weak AGCapture *weak = self;
    VTCompressionSessionEncodeFrameWithOutputHandler(_session, image, time, kCMTimeInvalid, (__bridge CFDictionaryRef)options, NULL,
        ^(OSStatus status, __unused VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
            if (!status && sample) [weak encoded:sample];
        });
}

- (void)encoded:(CMSampleBufferRef)sample {
    static const uint8_t start[4] = {0, 0, 0, 1};
    CFArrayRef list = CMSampleBufferGetSampleAttachmentsArray(sample, false);
    BOOL key = !list || !CFArrayGetCount(list) || !CFDictionaryContainsKey(CFArrayGetValueAtIndex(list, 0), kCMSampleAttachmentKey_NotSync);
    NSMutableData *out = [NSMutableData data];
    if (key) {
        CMFormatDescriptionRef f = CMSampleBufferGetFormatDescription(sample);
        size_t count = 0, n = 0;
        const uint8_t *p = NULL;
        for (size_t i = 0; i == 0 || i < count; i++) {
            OSStatus e = self.hevc ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(f, i, &p, &n, &count, NULL)
                                   : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(f, i, &p, &n, &count, NULL);
            if (e) break;
            [out appendBytes:start length:4];
            [out appendBytes:p length:n];
        }
    }
    // Each unit's four-byte length becomes a start code.
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
    size_t total = block ? CMBlockBufferGetDataLength(block) : 0;
    if (!total) return;
    NSMutableData *body = [NSMutableData dataWithLength:total];
    if (CMBlockBufferCopyDataBytes(block, 0, total, body.mutableBytes)) return;
    const uint8_t *b = body.bytes;
    for (size_t i = 0; i + 4 <= total;) {
        size_t n = (size_t)b[i] << 24 | b[i + 1] << 16 | b[i + 2] << 8 | b[i + 3];
        i += 4;
        if (n > total - i) return;
        [out appendBytes:start length:4];
        [out appendBytes:b + i length:n];
        i += n;
    }
    double age = CMTimeGetSeconds(CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), CMSampleBufferGetPresentationTimeStamp(sample)));
    self.video(self.context, out.bytes, out.length, key, MAX(0, age));
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
    if (_closed) return;
    if (type == SCStreamOutputTypeAudio) { [self sound:sample]; return; }
    CVPixelBufferRef image = CMSampleBufferGetImageBuffer(sample);
    if (!image) return; // nothing changed on the screen
    CVPixelBufferRetain(image);
    if (_last) CVPixelBufferRelease(_last);
    _last = image;
    [self encode:image at:CMSampleBufferGetPresentationTimeStamp(sample)];
}

- (void)sound:(CMSampleBufferRef)sample {
    CMItemCount frames = CMSampleBufferGetNumSamples(sample);
    const AudioStreamBasicDescription *f = CMAudioFormatDescriptionGetStreamBasicDescription(CMSampleBufferGetFormatDescription(sample));
    if (!frames || !f || !(f->mFormatFlags & kAudioFormatFlagIsFloat) || f->mBitsPerChannel != 32) return;
    char room[sizeof(AudioBufferList) + sizeof(AudioBuffer)];
    AudioBufferList *list = (AudioBufferList *)room;
    CMBlockBufferRef block = NULL;
    if (CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, NULL, list, sizeof room, NULL, NULL, 0, &block)) return;
    BOOL split = list->mNumberBuffers > 1;
    UInt32 sides = split ? 1 : f->mChannelsPerFrame;
    const float *left = list->mBuffers[0].mData, *right = split ? list->mBuffers[1].mData : left + (sides > 1 ? 1 : 0);
    if (left && right && list->mBuffers[0].mDataByteSize >= frames * sides * 4) {
        NSMutableData *out = [NSMutableData dataWithLength:frames * 4];
        int16_t *o = out.mutableBytes;
        for (CMItemCount i = 0; i < frames; i++) {
            o[2 * i] = (int16_t)(MAX(-1, MIN(1, left[i * sides])) * 32767);
            o[2 * i + 1] = (int16_t)(MAX(-1, MIN(1, right[i * sides])) * 32767);
        }
        self.audio(self.context, out.bytes, out.length);
    }
    if (block) CFRelease(block);
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    if (!_closed) self.fail(self.context, error.localizedDescription.UTF8String);
}

- (void)key {
    dispatch_async(self.queue, ^{
        self->_keyNext = YES;
        // A still screen sends nothing by itself, so the last picture goes again.
        if (self->_last) [self encode:self->_last at:CMClockGetTime(CMClockGetHostTimeClock())];
    });
}

- (void)bitrate:(int)kbps {
    dispatch_async(self.queue, ^{ if (self->_session) set(self->_session, kVTCompressionPropertyKey_AverageBitRate, @(kbps * 1000)); });
}

- (void)close {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [self.stream stopCaptureWithCompletionHandler:^(__unused NSError *e) { dispatch_semaphore_signal(done); }];
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
    dispatch_sync(self.queue, ^{
        self->_closed = YES;
        if (self->_session) {
            VTCompressionSessionCompleteFrames(self->_session, kCMTimeInvalid);
            VTCompressionSessionInvalidate(self->_session);
            CFRelease(self->_session);
            self->_session = NULL;
        }
        if (self->_last) CVPixelBufferRelease(self->_last);
        self->_last = NULL;
    });
}
@end

void *ag_mac_open(int width, int height, int fps, int hevc, int kbps, void *context, video_fn video, audio_fn audio, fail_fn fail, char *why, size_t room) {
    @autoreleasepool {
        __block SCShareableContent *content = nil;
        __block NSString *problem = @"macOS didn't answer";
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *c, NSError *e) {
            content = c;
            if (e) problem = e.localizedDescription;
            dispatch_semaphore_signal(done);
        }];
        dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC));
        SCDisplay *display = nil;
        for (SCDisplay *d in content.displays) if (!display || d.displayID == CGMainDisplayID()) display = d;
        if (!display) {
            snprintf(why, room, "%s. Allow Afterglow Streamer in System Settings, Privacy & Security, Screen & System Audio Recording.", problem.UTF8String);
            return NULL;
        }
        CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display.displayID);
        double w = mode ? CGDisplayModeGetPixelWidth(mode) : display.width, h = mode ? CGDisplayModeGetPixelHeight(mode) : display.height;
        if (mode) CFRelease(mode);
        double s = MIN(1, MIN(width / w, height / h));
        AGCapture *a = [AGCapture new];
        a.context = context; a.video = video; a.audio = audio; a.fail = fail; a.hevc = hevc;
        a.queue = dispatch_queue_create("afterglow.capture", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        SCStreamConfiguration *c = [SCStreamConfiguration new];
        c.width = (size_t)(w * s) & ~1;
        c.height = (size_t)(h * s) & ~1;
        c.minimumFrameInterval = CMTimeMake(1, fps);
        c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
        c.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2;
        c.showsCursor = YES;
        c.queueDepth = 4;
        c.capturesAudio = YES;
        c.sampleRate = 48000;
        c.channelCount = 2;
        c.excludesCurrentProcessAudio = YES;
        NSString *bad = [a startEncoderWidth:(int)c.width height:(int)c.height fps:fps kbps:kbps];
        if (bad) { snprintf(why, room, "%s", bad.UTF8String); return NULL; }
        SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
        a.stream = [[SCStream alloc] initWithFilter:filter configuration:c delegate:a];
        NSError *e = nil;
        [a.stream addStreamOutput:a type:SCStreamOutputTypeScreen sampleHandlerQueue:a.queue error:&e];
        [a.stream addStreamOutput:a type:SCStreamOutputTypeAudio sampleHandlerQueue:a.queue error:nil];
        __block NSError *failed = e;
        if (!e) {
            [a.stream startCaptureWithCompletionHandler:^(NSError *x) { failed = x; dispatch_semaphore_signal(done); }];
            dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC));
        }
        if (failed) { snprintf(why, room, "%s", failed.localizedDescription.UTF8String); return NULL; }
        return (void *)CFBridgingRetain(a);
    }
}

void ag_mac_key(void *a) { [(__bridge AGCapture *)a key]; }
void ag_mac_bitrate(void *a, int kbps) { [(__bridge AGCapture *)a bitrate:kbps]; }
void ag_mac_close(void *a) { @autoreleasepool { AGCapture *c = CFBridgingRelease(a); [c close]; } }

// Input.

int ag_mac_may_press(void) {
    return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge id)kAXTrustedCheckOptionPrompt: @YES});
}

static CGPoint where(void) {
    CGEventRef e = CGEventCreate(NULL);
    CGPoint p = CGEventGetLocation(e);
    CFRelease(e);
    return p;
}

static void post(CGEventRef e) { if (e) { CGEventPost(kCGHIDEventTap, e); CFRelease(e); } }
static int held[3];

void ag_mac_press(uint16_t key, int down) { post(CGEventCreateKeyboardEvent(NULL, key, down)); }

void ag_mac_letter(uint32_t c) {
    UniChar u[2];
    size_t n = c > 0xffff ? 2 : 1;
    if (n == 2) { u[0] = 0xd800 + ((c - 0x10000) >> 10); u[1] = 0xdc00 + ((c - 0x10000) & 0x3ff); } else u[0] = c;
    for (int down = 1; down >= 0; down--) {
        CGEventRef e = CGEventCreateKeyboardEvent(NULL, 0, down);
        CGEventKeyboardSetUnicodeString(e, n, u);
        post(e);
    }
}

static void moved(CGPoint p, int dx, int dy) {
    CGEventType type = held[0] ? kCGEventLeftMouseDragged : held[1] ? kCGEventRightMouseDragged : held[2] ? kCGEventOtherMouseDragged : kCGEventMouseMoved;
    CGEventRef e = CGEventCreateMouseEvent(NULL, type, p, held[1] ? kCGMouseButtonRight : held[2] ? kCGMouseButtonCenter : kCGMouseButtonLeft);
    CGEventSetIntegerValueField(e, kCGMouseEventDeltaX, dx);
    CGEventSetIntegerValueField(e, kCGMouseEventDeltaY, dy);
    post(e);
}

void ag_mac_move(uint16_t x, uint16_t y) {
    CGRect b = CGDisplayBounds(CGMainDisplayID());
    CGPoint old = where(), p = CGPointMake(b.origin.x + x / 65535.0 * (b.size.width - 1), b.origin.y + y / 65535.0 * (b.size.height - 1));
    moved(p, (int)(p.x - old.x), (int)(p.y - old.y));
}

void ag_mac_nudge(int dx, int dy) {
    CGRect b = CGDisplayBounds(CGMainDisplayID());
    CGPoint p = where();
    p.x = MAX(CGRectGetMinX(b), MIN(CGRectGetMaxX(b) - 1, p.x + dx));
    p.y = MAX(CGRectGetMinY(b), MIN(CGRectGetMaxY(b) - 1, p.y + dy));
    moved(p, dx, dy);
}

void ag_mac_button(int button, int down) {
    static const CGEventType types[3][2] = {{kCGEventLeftMouseUp, kCGEventLeftMouseDown}, {kCGEventRightMouseUp, kCGEventRightMouseDown}, {kCGEventOtherMouseUp, kCGEventOtherMouseDown}};
    held[button] = down;
    post(CGEventCreateMouseEvent(NULL, types[button][down ? 1 : 0], where(), (CGMouseButton)button));
}

void ag_mac_wheel(int dx, int dy) { post(CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 2, dy / 4, dx / 4)); }
