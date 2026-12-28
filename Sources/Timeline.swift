import CoreAudio
import Foundation
import Synchronization

/// Test signals. Defined in app time, so they go through the same delays as the music.
enum TestSignal: Int { case none = 0, beep, clicks, chirp, noise, sweep }

/// Shared buffer of captured audio, tied to the Mac's clock.
/// Written by one capture thread, read by each speaker in its own thread.
final class Timeline {
    static let size = 1 << 17                 // 2.7 s at 48 kHz
    static let mask = size - 1
    private struct Anchor { var index: Double; var host: Double }

    let rate: Double
    let ring = UnsafeMutablePointer<Float>.allocate(capacity: Timeline.size * 2)
    /// Rear pair, only in surround mode.
    let back: UnsafeMutablePointer<Float>?
    let surround: SurroundMix?
    let night: NightMode
    private let anchors = UnsafeMutablePointer<Anchor>.allocate(capacity: 64)
    private let anchorCount = Atomic<Int>(1)
    let written = Atomic<Int>(0)
    private var started = false
    private(set) var resyncs = 0

    let testKind = Atomic<Int>(0)
    var testStart = 0.0
    var testSlots = 1

    init(rate: Double, host: Double = HostClock.now, surround: SurroundMix? = nil) {
        self.rate = rate
        self.surround = surround
        night = NightMode(rate: rate)
        back = surround == nil ? nil : .allocate(capacity: Timeline.size * 2)
        back?.initialize(repeating: 0, count: Timeline.size * 2)
        ring.initialize(repeating: 0, count: Timeline.size * 2)
        anchors.initialize(repeating: Anchor(index: 0, host: host), count: 64)
    }
    deinit { ring.deallocate(); back?.deallocate(); anchors.deallocate() }

    /// Whether at least one buffer has arrived.
    var live: Bool { anchorCount.load(ordering: .acquiring) > 1 }

    /// Frame index for a moment on the Mac's clock.
    func index(at host: Double) -> Double {
        let a = anchors[(anchorCount.load(ordering: .acquiring) - 1) & 63]
        return a.index + (host - a.host) * rate
    }
    func host(of index: Double) -> Double {
        let a = anchors[(anchorCount.load(ordering: .acquiring) - 1) & 63]
        return a.host + (index - a.index) / rate
    }

    func write(_ buffer: AudioBuffer, host: Double) {
        guard let src = buffer.mData?.assumingMemoryBound(to: Float.self), buffer.mNumberChannels > 0 else { return }
        let ch = Int(buffer.mNumberChannels)
        let frames = Int(buffer.mDataByteSize) / 4 / ch
        var end = written.load(ordering: .relaxed)
        let expected = Int(index(at: host).rounded())
        // Capture may have paused while nothing was playing: fill the gap with silence.
        if abs(expected - end) > Int(rate * 0.01) {
            if started { resyncs += 1 }
            if expected > end {
                for i in max(end, expected - Timeline.size)..<expected {
                    ring[(i & Timeline.mask) * 2] = 0
                    ring[(i & Timeline.mask) * 2 + 1] = 0
                    if let back { back[(i & Timeline.mask) * 2] = 0; back[(i & Timeline.mask) * 2 + 1] = 0 }
                }
            }
            end = max(0, expected)
        }
        started = true
        if let surround, let back {
            surround.begin(src, stride: ch, frames: frames)
            for i in 0..<frames {
                let j = (end + i) & Timeline.mask
                var v = surround.fold(src + i * ch, ch, Float(i) / Float(frames))
                v *= night.next(max(v.x * v.x, v.y * v.y, (v.z * v.z + v.w * v.w) * 0.5))
                ring[j * 2] = v.x; ring[j * 2 + 1] = v.y
                back[j * 2] = v.z; back[j * 2 + 1] = v.w
            }
        } else {
            for i in 0..<frames {
                let j = (end + i) & Timeline.mask
                let l = src[i * ch], r = ch > 1 ? src[i * ch + 1] : l
                let g = night.next(max(l * l, r * r))
                ring[j * 2] = l * g
                ring[j * 2 + 1] = r * g
            }
        }
        let n = anchorCount.load(ordering: .relaxed)
        anchors[n & 63] = Anchor(index: Double(end), host: host)
        written.store(end + frames, ordering: .releasing)
        anchorCount.store(n + 1, ordering: .releasing)
    }

    func setTest(_ kind: TestSignal, slots: Int = 1) {
        testKind.store(0, ordering: .releasing)
        guard kind != .none else { return }
        if kind == .noise { Noise.prepare() }
        testSlots = max(1, slots)
        testStart = index(at: HostClock.now) + rate * 0.3
        testKind.store(kind.rawValue, ordering: .releasing)
    }

    /// nil means no test is running and music should play.
    @inline(__always)
    func testValue(_ kind: Int, slot: Int, at position: Double) -> Float? {
        let t = (position - testStart) / rate
        switch kind {
        case TestSignal.beep.rawValue:
            if t > 1.3 { return nil }
            guard slot >= 0, t >= 0, t < 1.2 else { return 0 }
            return Float(sin(2 * .pi * 440 * t) * min(1, min(t, 1.2 - t) / 0.03)) * 0.2
        case TestSignal.clicks.rawValue:
            guard slot >= 0, t >= 0 else { return 0 }
            let p = t.truncatingRemainder(dividingBy: 0.8)
            return p < 0.012 ? Float(sin(2 * .pi * 1500 * p) * (1 - p / 0.012)) * 0.35 : 0
        case TestSignal.chirp.rawValue:
            guard slot >= 0, t >= 0, t < Chirp.total(testSlots) else { return 0 }
            let own = t - Double(slot) * Chirp.slot
            guard own >= 0 else { return 0 }
            return Float(Chirp.value(own.truncatingRemainder(dividingBy: Double(testSlots) * Chirp.slot)) * 0.35)
        case TestSignal.noise.rawValue:
            guard slot >= 0, t >= 0, t < Noise.total(testSlots) else { return 0 }
            let own = t - Double(slot) * Noise.slot
            guard own >= 0 else { return 0 }
            return Noise.value(own.truncatingRemainder(dividingBy: Double(testSlots) * Noise.slot))
        case TestSignal.sweep.rawValue:
            guard slot >= 0, t >= 0 else { return 0 }
            return Float(Sweep.value(t - Double(slot) * Sweep.slot) * Sweep.level)
        default:
            return nil
        }
    }
}
