import CryptoKit
import Foundation
import Network

/// How a stream is going.
public struct StreamNumbers: Equatable, Sendable {
    public var roundTripMs = 0.0
    /// From the computer's screen to the last byte of the frame being here, middle of the last second.
    public var ageMs = 0.0
    public var framesPerSecond = 0.0
    public var megabits = 0.0
    public var lostPercent = 0.0
    public var rebuilt = 0
    public var lostFrames = 0
    public init() {}
}

public enum StreamState: Equatable, Sendable {
    case connecting
    /// The first answer has come. `pads` is whether games there see a real controller.
    case connected(name: String, pads: Bool)
    /// Nothing heard for a while; still trying every address the computer has.
    case searching
    case ended(Ending)

    public enum Ending: Equatable, Sendable { case noAnswer, byComputer, byPhone, lost }
}

/// What the stream wants of the picture.
public struct StreamWish: Sendable {
    public var width = 1920, height = 1080, fps = 60, hevc = true, maxKbps = 40_000
    public init() {}
}

/// A session with a computer: joins, keeps joined as the phone changes networks, and hands over
/// frames and sound. Everything happens on its own queue; the callbacks come on it too.
public final class StreamClient: @unchecked Sendable {
    public var onFrame: (@Sendable (EncodedFrame) -> Void)?
    /// 5 ms of 48 kHz stereo, 16-bit, and its number.
    public var onSound: (@Sendable (UInt32, Data) -> Void)?
    public var onState: (@Sendable (StreamState) -> Void)?
    public var onNumbers: (@Sendable (StreamNumbers) -> Void)?
    /// A game's rumble: controller, low motor, high motor, 0...1.
    public var onRumble: (@Sendable (Int, Float, Float) -> Void)?

    public let queue = DispatchQueue(label: "afterglow.stream", qos: .userInteractive)
    private let computer: Computer
    private let mine: Curve25519.KeyAgreement.PrivateKey
    private let secret: Data?
    private let wish: StreamWish
    private let phoneName: String

    // All of this is touched on `queue` alone.
    private var links: [NWConnection] = []
    private var active: NWConnection?
    private var channel: Channel?
    private var handshake: Handshake?
    private var question = Data()
    private let index = UInt32.random(in: 1...UInt32.max)
    private var state = StreamState.connecting
    private var timer: DispatchSourceTimer?
    private var began: UInt64 = 0, asked: UInt64 = 0, heard: UInt64 = 0, searched: UInt64 = 0
    private var assembler = Assembler()
    private var hostName = ""
    private var highest: UInt64 = 0, base: UInt64 = 0, mark: UInt64 = 0, counted: UInt64 = 0, later: UInt64 = 0
    private var bytesNow = 0, delays: [Int32] = [], zero: UInt32?, least: (Int32, Int32, UInt64) = (.max, .max, 0)
    private var roundTrip: UInt64 = 0
    private var offset: (UInt64, Int64)? { didSet { clock.withLock { ahead = offset?.1 } } }
    // The computer's clock less this one's, for any queue: a picture asks from inside its decode.
    private let clock = NSLock()
    private var ahead: Int64?
    private var lastPing: UInt64 = 0, lastFeedback: UInt64 = 0, lastNumbers: UInt64 = 0
    private var newest: UInt32 = 0
    private var second = (bytes: 0, frames: 0, expected: UInt64(0), received: UInt64(0), ages: [UInt64]())
    private var events: [InputEvent] = [], firstEvent: UInt32 = 0, eventsSent: UInt64 = 0
    private var pads: [UInt8: (state: PadState, sequence: UInt32, sent: UInt64)] = [:]

    /// `secret` is an invitation's, the first time only.
    public init(computer: Computer, key: Curve25519.KeyAgreement.PrivateKey, secret: Data? = nil, wish: StreamWish = .init(), phoneName: String) {
        (self.computer, mine, self.secret, self.wish, self.phoneName) = (computer, key, secret, wish, phoneName)
    }

    public static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1000 }

    /// The computer's clock, now, in µs.
    public func hostNow() -> UInt64? { clock.withLock { ahead }.map { UInt64(max(0, Int64(Self.now()) + $0)) } }

    public func start() {
        queue.async { [self] in
            began = Self.now()
            do {
                var h = try Handshake(mine: mine, host: computer.key, secret: secret)
                question = try h.question(index: index, payload: hello())
                handshake = h
            } catch { return end(.noAnswer) }
            open()
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(4), leeway: .milliseconds(1))
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
        }
    }

    public func stop() { queue.async { self.send(Data([Wire.bye])); self.end(.byPhone) } }

    /// A controller's state as it is now. Sent at once when it changed, and again while it is held,
    /// so a lost packet is made good within a few milliseconds.
    public func pad(_ index: Int, _ s: PadState) {
        queue.async { [self] in
            guard (0..<4).contains(index) else { return }
            let i = UInt8(index)
            let old = pads[i]
            if old?.state == s { return }
            pads[i] = (s, (old?.sequence ?? 0) + 1, Self.now())
            send(s.pack(index: i, sequence: pads[i]!.sequence))
        }
    }

    public func input(_ e: InputEvent) {
        queue.async { [self] in
            // A mouse move replaces one that has not gone yet.
            events.append(e)
            sendEvents()
        }
    }

    private func hello() -> Data {
        var d = Data([1])
        d.append(UInt64(Date().timeIntervalSince1970 * 1e6).littleEndianBytes)
        d.append(UInt16(clamping: wish.width).littleEndianBytes)
        d.append(UInt16(clamping: wish.height).littleEndianBytes)
        d.append(UInt8(clamping: wish.fps))
        d.append(wish.hevc ? 1 : 0)
        d.append(UInt32(clamping: wish.maxKbps).littleEndianBytes)
        var name = phoneName
        while name.utf8.count > 64 { name.removeLast() }
        d.append(UInt8(name.utf8.count))
        d.append(Data(name.utf8))
        return d + Data(count: 128 - d.count)
    }

    /// A socket to every address the computer has; the one that answers is used.
    private func open() {
        for old in links where old !== active { old.cancel() }
        links = active.map { [$0] } ?? []
        for a in computer.addresses.compactMap(Address.init) {
            let p = NWParameters.udp
            p.serviceClass = .interactiveVideo
            p.includePeerToPeer = false
            let c = NWConnection(host: NWEndpoint.Host(a.host), port: NWEndpoint.Port(rawValue: a.port)!, using: p)
            c.stateUpdateHandler = { [weak self, weak c] s in
                guard let self, let c else { return }
                if case .ready = s { self.greet(c) }
            }
            links.append(c)
            c.start(queue: queue)
            receive(on: c)
        }
    }

    private func greet(_ c: NWConnection) {
        if channel == nil { c.send(content: question, completion: .idempotent) } else { ping(on: c) }
    }

    private func receive(on c: NWConnection) {
        c.receiveMessage { [weak self, weak c] d, _, _, error in
            guard let self, let c else { return }
            if let d { self.take(d, from: c) }
            if error == nil { self.receive(on: c) }
        }
    }

    private func send(_ message: Data, on c: NWConnection? = nil) {
        guard let channel, let c = c ?? active, let p = channel.seal(message) else { return }
        c.send(content: p, completion: .idempotent)
    }

    private func ping(on c: NWConnection? = nil) {
        lastPing = Self.now()
        send(Data([Wire.ping]) + lastPing.littleEndianBytes, on: c)
    }

    private func change(_ s: StreamState) {
        if s != state { state = s; onState?(s) }
    }

    private func end(_ why: StreamState.Ending) {
        if case .ended = state { return }
        timer?.cancel()
        timer = nil
        // After the last packet has gone.
        let all = links
        queue.asyncAfter(deadline: .now() + 0.1) { all.forEach { $0.cancel() } }
        links = []
        active = nil
        channel = nil
        change(.ended(why))
    }

    private func tick() {
        let now = Self.now()
        guard channel != nil else {
            if now - began > 5_000_000 { return end(.noAnswer) }
            if now - asked > 250_000 {
                asked = now
                for c in links where c.state == .ready { c.send(content: question, completion: .idempotent) }
            }
            return
        }
        // Silence: the network may have changed, so every address is tried again on new sockets.
        // The computer answers whichever reaches it.
        if now - heard > 700_000, now - searched > 1_500_000 {
            searched = now
            change(.searching)
            active = nil
            open()
        }
        if now - heard > 30_000_000 { return end(.lost) }
        if now - lastPing > (offset == nil ? 20_000 : 200_000) { ping() }
        for (i, p) in pads where now - p.sent > (p.state.atRest ? 100_000 : 8_000) {
            pads[i] = (p.state, p.sequence + 1, now)
            send(p.state.pack(index: i, sequence: p.sequence + 1))
        }
        if !events.isEmpty, now - eventsSent > max(roundTrip * 3 / 2, 10_000) { sendEvents() }
        deliver(now)
        if now - lastFeedback > 50_000 { feedback(now) }
        if now - lastNumbers > 1_000_000 { numbers(now) }
    }

    private func sendEvents() {
        eventsSent = Self.now()
        send(InputEvent.pack(events, first: firstEvent))
    }

    private func deliver(_ now: UInt64) {
        let trip = max(roundTrip, 1000)
        for m in assembler.missing(now: now, roundTrip: trip) { send(m.pack()) }
        for f in assembler.ready(now: now, patience: min(trip * 2 + 15_000, 100_000)) {
            newest = f.number
            second.frames += 1
            if let offset { second.ages.append(UInt64(max(0, Int64(now) + offset.1 - Int64(f.captured)))) }
            onFrame?(f)
        }
    }

    private func feedback(_ now: UInt64) {
        let expected = mark + 1 > base ? mark + 1 - base : 0
        // The least waited lately: what a queue that never empties adds, without the wait that a
        // frame's own packets cause each other.
        delays.sort()
        let queued = delays.isEmpty ? 0 : UInt32(max(0, delays[delays.count / 10] &- min(least.0, least.1)))
        var d = Data([Wire.feedback])
        d.append(newest.littleEndianBytes)
        d.append(assembler.needKey ? 1 : 0)
        d.append(UInt16(clamping: expected).littleEndianBytes)
        d.append(UInt16(clamping: counted).littleEndianBytes)
        d.append(queued.littleEndianBytes)
        d.append(UInt32(clamping: UInt64(bytesNow) * 8_000 / max(now - lastFeedback, 1)).littleEndianBytes)
        send(d)
        second.expected += expected
        second.received += counted
        (base, mark, counted, later) = (mark + 1, highest, later, 0)
        bytesNow = 0
        delays.removeAll(keepingCapacity: true)
        lastFeedback = now
        if now - least.2 > 10_000_000 { least = (least.1, .max, now) }
    }

    private func numbers(_ now: UInt64) {
        var n = StreamNumbers()
        let span = Double(now - lastNumbers) / 1e6
        if lastNumbers != 0 {
            second.ages.sort()
            n.roundTripMs = Double(roundTrip) / 1000
            n.ageMs = second.ages.isEmpty ? 0 : Double(second.ages[second.ages.count / 2]) / 1000
            n.framesPerSecond = Double(second.frames) / span
            n.megabits = Double(second.bytes) * 8e-6 / span
            n.lostPercent = second.expected == 0 ? 0 : 100 * (1 - min(1, Double(second.received) / Double(second.expected)))
            (n.rebuilt, n.lostFrames) = (assembler.rebuilt, assembler.lostFrames)
            onNumbers?(n)
        }
        second = (0, 0, 0, 0, [])
        lastNumbers = now
    }

    private func take(_ packet: Data, from c: NWConnection) {
        guard let channel else {
            guard let handshake, let (made, said) = try? handshake.finish(packet, index: index), said.count >= 2, said[0] == 1, said.count >= 2 + Int(said[1]) else { return }
            channel = made
            active = c
            for other in links where other !== c { other.cancel() }
            links = [c]
            hostName = String(String(decoding: said[2..<(2 + Int(said[1]))], as: UTF8.self).unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            heard = Self.now()
            // This proves to the computer that the phone holds the key; the picture starts then.
            ping()
            return
        }
        guard let (m, n) = channel.open(packet) else { return }
        let now = Self.now()
        heard = now
        if active !== c, links.contains(where: { $0 === c }) {
            active = c
            for other in links where other !== c { other.cancel() }
            links = [c]
        }
        highest = max(highest, n)
        bytesNow += packet.count
        second.bytes += packet.count
        if n > mark { later += 1 } else if n >= base { counted += 1 }
        var r = Reader(m)
        switch r.number(UInt8.self) {
        case Wire.video:
            guard let (s, bytes) = Shard.unpack(m) else { return }
            // Against the first packet's, so that two unrelated clocks never meet the wrap.
            let raw = UInt32(truncatingIfNeeded: now) &- s.sent
            if zero == nil { zero = raw }
            let delay = Int32(bitPattern: raw &- zero!)
            least = (least.0 == .max ? delay : min(least.0, delay), min(least.1, delay), least.2)
            delays.append(delay)
            assembler.push(s, bytes, now: now)
            deliver(now)
        case Wire.audio:
            if let number = r.number(UInt32.self) { onSound?(number, Data(r.remaining)) }
        case Wire.pong:
            guard let sent = r.number(UInt64.self), let there = r.number(UInt64.self), now >= sent else { return }
            let trip = now - sent
            roundTrip = roundTrip == 0 ? trip : (roundTrip * 7 + trip) / 8
            if offset == nil || trip <= offset!.0 { offset = (trip, Int64(there) - Int64(sent + trip / 2)) }
        case Wire.status:
            let pads = (r.number(UInt8.self) ?? 0) & 1 != 0
            change(.connected(name: hostName, pads: pads))
            if r.number(UInt32.self) != nil, let count = r.number(UInt32.self) { assembler.sentUpTo(count) }
        case Wire.path:
            send(Data([Wire.pathAnswer]) + r.remaining, on: c)
        case Wire.eventsSeen:
            guard let seen = r.number(UInt32.self) else { return }
            let done = Int(seen &- firstEvent)
            if done > 0, done <= events.count { events.removeFirst(done); firstEvent = seen }
        case Wire.rumble:
            if let p = r.number(UInt8.self), let low = r.number(UInt16.self), let high = r.number(UInt16.self) { onRumble?(Int(p), Float(low) / 65535, Float(high) / 65535) }
        case Wire.bye:
            end(.byComputer)
        default: break
        }
    }
}
