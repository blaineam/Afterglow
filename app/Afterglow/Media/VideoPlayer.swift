@preconcurrency import AVFoundation
import CoreMedia
import Photos
import Metal
import CoreVideo

/// Plays a video from the Photos library or a file and hands each frame over as a Metal texture,
/// without copying: AVPlayerItemVideoOutput gives BGRA pixel buffers, wrapped through a texture
/// cache. Spatial (MV-HEVC) videos come through AVPlayerVideoOutput with both stereo views as a
/// tagged buffer group, each eye a texture, as the Unity plugin does. Logs [Video].
///
/// A player can give the sound and no picture (2026-11-07 for a spatial video; reported again on
/// 2026-12-17). Both outputs are watched by the wall clock from the moment the item is ready: the
/// spatial output is given two seconds, then the flat one takes over; the flat one is given two
/// seconds, then attached again with a seek to make it produce a frame, and two seconds after
/// that asked for half-float RGBA instead of BGRA. Each step is one [Video] line with the
/// player's status and the track's format. The retries have not been seen to fire on a phone.
final class VideoPlayer: @unchecked Sendable {
    let player = AVPlayer()
    private let device: MTLDevice
    private var cache: CVMetalTextureCache?
    private var output: AVPlayerItemVideoOutput?
    private var stereoOutput: AVPlayerVideoOutput?
    private var stereoFellBack = false
    private var playerItem: AVPlayerItem?
    /// True until the first picture of the current item is on screen: the viewer shows a spinner.
    private(set) var isLoading = false
    private let lock = NSLock()
    private var current: (texture: MTLTexture, ref: CVMetalTexture, buffer: CVPixelBuffer)?
    private var eyes: (left: MTLTexture, right: MTLTexture, refs: [CVMetalTexture], buffers: [CVPixelBuffer])?
    private var eyeArray: MTLTexture?
    private var lastFrameTime: Double = -1
    /// When the current item was first seen ready with no picture yet (the wall clock), or when
    /// the last retry was made; 0 before that.
    private var waitingSince: Double = 0
    /// 0 the first output, 1 attached again, 2 the half-float one (the last try).
    private var retryStage = 0
    private var failureLogged = false
    /// The video track's codec, size, depth and transfer function, for the log.
    private var videoFormat = "unknown"
    private var frames = 0
    private var lastLog: Double = 0
    private(set) var isStereo = false
    private(set) var naturalSize = CGSize.zero
    private var loggedFirst = false

    init(device: MTLDevice) {
        self.device = device
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        player.actionAtItemEnd = .none
        NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: nil) { [weak self] note in
            guard let self, let item = note.object as? AVPlayerItem, item === self.player.currentItem else { return }
            item.seek(to: .zero, completionHandler: nil)
        }
    }

    /// Seconds, 0 while nothing is loaded (an indefinite time is NaN, which no integer takes).
    var duration: Double { let d = player.currentItem?.duration.seconds ?? 0; return d.isFinite ? d : 0 }
    var time: Double { let t = player.currentTime().seconds; return t.isFinite ? t : 0 }
    var isPlaying: Bool { player.rate > 0 }

    /// Opens an item: a Photos asset (the library hands over the AVAsset) or a file.
    @MainActor
    func open(item: MediaItem, stereo: Bool) async {
        var avAsset: AVAsset?
        if let asset = item.asset {
            let boxed: Unchecked<AVAsset?> = await withCheckedContinuation { continuation in
                let options = PHVideoRequestOptions()
                options.isNetworkAccessAllowed = true
                options.deliveryMode = .highQualityFormat
                // The original, so a spatial video's second layer survives any edit.
                options.version = stereo ? .original : .current
                // Photos may call back more than once (a progress call, then the asset): the first
                // answer with an asset, or the first at all after that, is the one taken.
                let once = LockedValue<Bool>(false)
                PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { @Sendable av, _, info in
                    let inCloud = (info?[PHImageResultIsInCloudKey] as? Bool) ?? false
                    if av == nil && inCloud { return }
                    if once.value { return }
                    once.value = true
                    continuation.resume(returning: Unchecked(av))
                }
            }
            avAsset = boxed.value
        } else if let url = item.fileURL {
            avAsset = AVURLAsset(url: url, options: item.cookies.isEmpty ? nil : [AVURLAssetHTTPCookiesKey: item.cookies])
        }
        guard let avAsset else { log("[Video] Nothing to play"); return }
        let playerItem = AVPlayerItem(asset: avAsset)
        // The last video's item and outputs are let go before the tracks are loaded: loading
        // waits (on the network, for a video from the browser), the frame loop runs meanwhile,
        // and the watchdog would time the old item and spend the new one's retries on it.
        forget()
        var size = CGSize.zero
        // An HLS stream has no tracks to ask until it plays: that is not "no video track".
        var format = Self.formatWithoutTrack(remote: (avAsset as? AVURLAsset).map { !$0.url.isFileURL } ?? false)
        if let track = try? await avAsset.loadTracks(withMediaType: .video).first {
            size = (try? await track.load(.naturalSize)) ?? .zero
            format = Self.describe((try? await track.load(.formatDescriptions))?.first)
        }
        if avAsset is AVComposition { format += ", a composition (an edited or slow-motion video)" }
        // Again, now that nothing more is awaited: the watchdog's clock starts with this item.
        forget()
        naturalSize = size
        videoFormat = format
        if stereo {
            // Both stereo views, as the Unity plugin asks: the stereoscopic preset first, the
            // monoscopic as the fallback, BGRA and Metal-compatible, the output set before the item.
            // In Swift a tag collection is an array of tags: the stereoscopic preset (both eyes)
            // first, a monoscopic one (the left eye alone) as the fallback.
            let collections: [[CMTag]] = [[.stereoView(.leftEye), .stereoView(.rightEye)], [.stereoView(.leftEye)]]
            let specification = AVVideoOutputSpecification(tagCollections: collections)
            specification.defaultPixelBufferAttributes = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                                          kCVPixelBufferMetalCompatibilityKey as String: true]
            let stereoOutput = AVPlayerVideoOutput(specification: specification)
            player.videoOutput = stereoOutput
            lock.withLock {
                self.stereoOutput = stereoOutput
                self.output = nil
                self.playerItem = playerItem
            }
        } else {
            let output = Self.flatOutput(kCVPixelFormatType_32BGRA)
            playerItem.add(output)
            player.videoOutput = nil
            lock.withLock {
                self.output = output
                self.stereoOutput = nil
                self.playerItem = playerItem
            }
        }
        isLoading = true
        player.replaceCurrentItem(with: playerItem)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        player.play()
        log("[Video] Playing \(item.kind.rawValue) \(Int(naturalSize.width))x\(Int(naturalSize.height)), \(Int(item.duration)) s\(stereo ? ", asking for both eyes" : ""), \(videoFormat)")
    }

    /// Lets go of the item, its outputs, the picture and the watchdog's state, so the frame loop
    /// has nothing of the last video to time or to show.
    private func forget() {
        lock.withLock {
            playerItem = nil
            output = nil
            stereoOutput = nil
            current = nil
            eyes = nil
            eyeArray = nil
            isStereo = false
            loggedFirst = false
        }
        // A reopened video starts at the same presentation time as the last one's first frame:
        // -1 is no frame's time, so the first tagged frame is never taken for a repeat.
        lastFrameTime = -1
        frames = 0
        waitingSince = 0
        retryStage = 0
        failureLogged = false
        stereoFellBack = false
    }

    /// What the log says of a video whose asset gave no video track when asked.
    static func formatWithoutTrack(remote: Bool) -> String {
        remote ? "a stream, its format not known before it plays" : "no video track"
    }

    private static func flatOutput(_ pixelFormat: OSType) -> AVPlayerItemVideoOutput {
        AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
                                                        kCVPixelBufferMetalCompatibilityKey as String: true])
    }

    /// A track's format in a few words: "hvc1 3840x2160 10-bit ITU_R_2100_HLG".
    static func describe(_ description: CMFormatDescription?) -> String {
        guard let description else { return "format unknown" }
        let size = CMVideoFormatDescriptionGetDimensions(description)
        var text = "\(fourCC(CMFormatDescriptionGetMediaSubType(description))) \(size.width)x\(size.height)"
        if let bits = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent) as? NSNumber { text += " \(bits.intValue)-bit" }
        if let transfer = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String { text += " " + transfer }
        return text
    }

    /// A four-character code as text ("hvc1"), with anything unprintable as a question mark.
    static func fourCC(_ code: FourCharCode) -> String {
        String([24, 16, 8, 0].map { shift -> Character in
            let byte = UInt8((code >> shift) & 0xFF)
            return byte >= 32 && byte < 127 ? Character(UnicodeScalar(byte)) : "?"
        })
    }

    /// What the watchdog does about a flat output that has given no picture: nothing while it
    /// has waited under two seconds, then the next stage, then nothing more.
    static func nextRetry(stage: Int, waited: Double) -> Int? {
        waited > 2 && stage < 2 ? stage + 1 : nil
    }

    private func status(_ item: AVPlayerItem) -> String {
        let shown = item.presentationSize
        var text = "player \(player.status.rawValue), item \(item.status.rawValue), rate \(player.rate), at \(String(format: "%.1f", time)) s, presenting \(Int(shown.width))x\(Int(shown.height))"
        if let error = item.error ?? player.error { text += ", error: \(error.localizedDescription)" }
        return text
    }

    func pause() { player.pause() }

    func togglePlay() {
        if isPlaying { player.pause() } else { player.play() }
    }

    func skip(_ seconds: Double) {
        let target = max(0, min(duration, time + seconds))
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func seek(fraction: Double) {
        guard duration > 0 else { return }
        player.seek(to: CMTime(seconds: duration * fraction, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func close() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        player.videoOutput = nil
        forget()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// The frame for the display time: a flat texture, or a two-slice array for a spatial video.
    func frame(at hostTime: Double) -> (texture: MTLTexture?, eyes: MTLTexture?) {
        guard let cache else { return (nil, nil) }
        let wall = CACurrentMediaTime()
        // The item and its outputs as they are now: open() and close() change them on the main
        // thread while this runs on the render thread.
        let (playerItem, output, stereoOutput) = lock.withLock { (self.playerItem, self.output, self.stereoOutput) }
        // The watchdog's clock: the wall clock, from when the item is ready and not buffering.
        // Playback time stands still for a paused player, and the picture is missing then too.
        if !loggedFirst, let playerItem {
            if playerItem.status == .failed, !failureLogged {
                failureLogged = true
                log("[Video] The item failed (\(status(playerItem)), \(videoFormat))")
            }
            // Buffering is not "no picture": the two seconds start again once it is through.
            if player.timeControlStatus == .waitingToPlayAtSpecifiedRate { waitingSince = 0 }
            else if waitingSince == 0, playerItem.status == .readyToPlay { waitingSince = wall }
        }
        if let stereoOutput {
            // No tagged buffers two seconds after the item was ready: the player gave the sound
            // and not the picture (owner, 2026-11-07); the flat output shows the file's base view.
            if !stereoFellBack, !loggedFirst, waitingSince > 0, wall - waitingSince > 2, let playerItem {
                stereoFellBack = true
                waitingSince = wall
                log("[Video] No stereo frames from the spatial output in 2 s (\(status(playerItem)), \(videoFormat)): showing the base view flat")
                let output = Self.flatOutput(kCVPixelFormatType_32BGRA)
                playerItem.add(output)
                player.videoOutput = nil
                lock.withLock {
                    // Only if this is still the video being shown: a new one may have been opened meanwhile.
                    guard self.playerItem === playerItem else { return }
                    self.stereoOutput = nil
                    self.output = output
                }
                return (nil, nil)
            }
            if let result = stereoOutput.taggedBuffers(forHostTime: CMClockGetTime(CMClockGetHostTimeClock())),
               result.presentationTime.seconds != lastFrameTime {
                lastFrameTime = result.presentationTime.seconds
                var left: CVPixelBuffer?, right: CVPixelBuffer?, any: CVPixelBuffer?
                for item in result.taggedBufferGroup {
                    guard case .pixelBuffer(let buffer) = item.buffer else { continue }
                    if any == nil { any = buffer }
                    if item.tags.contains(.stereoView(.leftEye)) { left = buffer }
                    else if item.tags.contains(.stereoView(.rightEye)) { right = buffer }
                }
                if let left, let right, let l = texture(from: left, cache: cache), let r = texture(from: right, cache: cache) {
                    lock.withLock {
                        eyes = (l.texture, r.texture, [l.ref, r.ref], [left, right])
                        isStereo = true
                    }
                    if !loggedFirst { loggedFirst = true; isLoading = false; log("[Video] Spatial video playing: \(l.texture.width)x\(l.texture.height) per eye, both eyes") }
                    frames += 1
                } else if let any, let t = texture(from: any, cache: cache) {
                    lock.withLock {
                        current = (t.texture, t.ref, any)
                        eyes = nil
                        isStereo = false
                    }
                    if !loggedFirst { loggedFirst = true; isLoading = false; log("[Video] Spatial video playing: one eye shown to both") }
                    frames += 1
                }
            }
        } else if let output {
            let itemTime = output.itemTime(forHostTime: hostTime)
            if output.hasNewPixelBuffer(forItemTime: itemTime), let buffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil),
               let t = texture(from: buffer, cache: cache) {
                lock.withLock { current = (t.texture, t.ref, buffer) }
                frames += 1
                if !loggedFirst {
                    loggedFirst = true
                    isLoading = false
                    log("[Video] Playing \(t.texture.width)x\(t.texture.height)\(retryStage == 0 ? "" : " after retry \(retryStage)")")
                }
            } else if !loggedFirst, waitingSince > 0, let playerItem, let stage = Self.nextRetry(stage: retryStage, waited: wall - waitingSince) {
                // Sound and no picture: the output has given nothing two seconds after the item
                // was ready. First the same output attached again, now that the item is ready,
                // with a seek to where it is, which makes an output produce a frame. Then
                // half-float RGBA, for a source the player will not convert to BGRA.
                retryStage = stage
                waitingSince = wall
                playerItem.remove(output)
                let next = Self.flatOutput(stage == 1 ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_64RGBAHalf)
                playerItem.add(next)
                lock.withLock { if self.playerItem === playerItem { self.output = next } }
                player.seek(to: player.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero)
                log("[Video] No picture from the player in 2 s (\(status(playerItem)), \(videoFormat)): retry \(stage), "
                    + (stage == 1 ? "the output attached again" : "asking for half-float RGBA"))
            } else if !loggedFirst, !failureLogged, retryStage == 2, waitingSince > 0, wall - waitingSince > 2, let playerItem {
                failureLogged = true
                log("[Video] Still no picture after both retries (\(status(playerItem)), \(videoFormat))")
            }
        }
        CVMetalTextureCacheFlush(cache, 0)
        let now = wall
        if now - lastLog >= 5 {
            if lastLog > 0 { log(String(format: "[Video] %.1f frames/s, at %.0f of %.0f s", Double(frames) / (now - lastLog), time, duration)) }
            lastLog = now
            frames = 0
        }
        return lock.withLock {
            if let eyes {
                // The two eyes as one array for the shader: blitted when either changes.
                return (nil, eyeArrayFor(eyes.left, eyes.right))
            }
            return (current?.texture, nil)
        }
    }

    private func eyeArrayFor(_ left: MTLTexture, _ right: MTLTexture) -> MTLTexture? {
        if eyeArray == nil || eyeArray!.width != left.width || eyeArray!.height != left.height {
            let d = MTLTextureDescriptor()
            d.textureType = .type2DArray
            d.arrayLength = 2
            d.pixelFormat = left.pixelFormat
            d.width = left.width
            d.height = left.height
            d.usage = .shaderRead
            d.storageMode = .private
            eyeArray = device.makeTexture(descriptor: d)
        }
        guard let eyeArray, let queue = blitQueue ?? device.makeCommandQueue() else { return nil }
        blitQueue = queue
        guard let buffer = queue.makeCommandBuffer(), let blit = buffer.makeBlitCommandEncoder() else { return eyeArray }
        let size = MTLSize(width: left.width, height: left.height, depth: 1)
        blit.copy(from: left, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: size, to: eyeArray, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.copy(from: right, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: size, to: eyeArray, destinationSlice: 1, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.endEncoding()
        buffer.commit()
        return eyeArray
    }
    private var blitQueue: MTLCommandQueue?

    private func texture(from buffer: CVPixelBuffer, cache: CVMetalTextureCache) -> (texture: MTLTexture, ref: CVMetalTexture)? {
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        // BGRA as asked for; half-float RGBA only from the watchdog's last retry.
        let format: MTLPixelFormat = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_64RGBAHalf ? .rgba16Float : .bgra8Unorm
        var cvTexture: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, format, width, height, 0, &cvTexture) == kCVReturnSuccess,
              let cvTexture, let texture = CVMetalTextureGetTexture(cvTexture) else { return nil }
        return (texture, cvTexture)
    }
}
