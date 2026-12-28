// Surround: apps play up to 7.1.4 into the free BlackHole driver, and its channels are folded into a front and a rear pair.
import AudioToolbox
import CoreAudio
import Foundation

/// Folds many channels into front left/right and rear left/right. Runs on the capture thread: no locks, no allocation.
final class SurroundMix {
    enum Format: Int {
        case stereo, surround51, surround71, atmos
        var title: String { ["stereo", "5.1", "7.1", "7.1.4 (Atmos)"][rawValue] }
    }
    private enum Role { case centre, side, back, top, other }

    /// Bass below this has no direction, so the rear speaker can play it for everyone.
    static let bassLimit = 80.0
    /// How many speakers stand behind; with none the rear pair is folded into the front. Set on the main thread.
    var rears = 1
    /// Extra level of the centre channel, which carries the voices. Set on the main thread.
    var voice: Float = 1
    private(set) var format = Format.stereo
    /// The rear pair carries real surround; otherwise rear speakers make their sound from stereo.
    var active: Bool { format != .stereo }

    private let channels: Int
    private let labels: [AudioChannelLabel]
    private let roles: [Role]
    private let rate: Double
    private let from: UnsafeMutablePointer<Float>, to: UnsafeMutablePointer<Float>
    private let heard: UnsafeMutablePointer<Double>
    private var quiet = 0.0          // seconds of silence so far
    private var clock = 0.0          // seconds of sound so far; silence does not count
    private var envelope: Float = 0
    private let release: Float
    private let low: Biquad

    init(labels given: [AudioChannelLabel], rate: Double) {
        // A device without a usable layout gets the order every player uses for 7.1.4.
        let known = given.contains(kAudioChannelLabel_Left) && given.contains(kAudioChannelLabel_Center)
        labels = known ? given : Array(SurroundDevice.order.prefix(max(2, given.count)))
        channels = labels.count
        self.rate = rate
        release = Float(exp(-1 / (0.2 * rate)))
        low = Biquad(lowPass: SurroundMix.bassLimit, rate: rate)
        roles = labels.map { l in
            switch l {
            case kAudioChannelLabel_Center, kAudioChannelLabel_LFEScreen: .centre
            case kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround, kAudioChannelLabel_CenterSurround,
                 kAudioChannelLabel_LeftSurroundDirect, kAudioChannelLabel_RightSurroundDirect: .side
            case kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_RearSurroundRight: .back
            case kAudioChannelLabel_VerticalHeightLeft, kAudioChannelLabel_VerticalHeightRight,
                 kAudioChannelLabel_LeftTopMiddle, kAudioChannelLabel_RightTopMiddle,
                 kAudioChannelLabel_LeftTopRear, kAudioChannelLabel_RightTopRear: .top
            default: .other
            }
        }
        from = .allocate(capacity: channels * 4); from.initialize(repeating: 0, count: channels * 4)
        to = .allocate(capacity: channels * 4); to.initialize(repeating: 0, count: channels * 4)
        heard = .allocate(capacity: channels); heard.initialize(repeating: -1000, count: channels)
        route()
        from.update(from: to, count: channels * 4)
    }
    deinit { from.deallocate(); to.deallocate(); heard.deallocate() }

    /// Looks at the next buffer: which channels play, and so where each one should go.
    func begin(_ src: UnsafePointer<Float>, stride: Int, frames: Int) {
        var any = false
        for c in 0..<min(channels, stride) {
            var top: Float = 0
            for i in 0..<frames { top = max(top, abs(src[i * stride + c])) }
            if top > 0.00002 { heard[c] = clock; any = true }
        }
        if any { clock += Double(frames) / rate; quiet = 0 } else { quiet += Double(frames) / rate }
        // A pause this long usually means another track, perhaps with fewer channels.
        if quiet > 1.5 { for c in 0..<channels where roles[c] != .centre { heard[c] = -1000 } }
        // A film may leave the rear silent for a while, so surround ends only after 5 s of plain stereo.
        // Until then a channel counts for a minute, or the side channels would jump whenever the back ones pause.
        var plays = (centre: false, side: false, back: false, top: false), surround = false
        for c in 0..<channels where roles[c] != .other && clock - heard[c] < 5 { surround = true }
        for c in 0..<channels where surround && clock - heard[c] < 60 {
            switch roles[c] {
            case .centre: plays.centre = true
            case .side: plays.side = true
            case .back: plays.back = true
            case .top: plays.top = true
            case .other: break
            }
        }
        // macOS puts the surrounds of many 5.1 files into the back channels, so back without side is still 5.1.
        format = plays.top ? .atmos : plays.back && plays.side ? .surround71 : surround ? .surround51 : .stereo
        from.update(from: to, count: channels * 4)
        route()
    }

    /// A left surround channel. A single rear speaker plays 0.7 of what is sent here, so together this is as loud as one full channel.
    /// Sound from behind is louder on the rear speaker, sound from the side on the side speaker.
    private func behind(_ side: Bool, _ single: Bool) -> SIMD4<Float> {
        if single {
            // Constant-power panning between a speaker at 90° and one at 180°, to the angles Dolby gives for 7.1:
            // side speakers stand at 90–110°, rear ones at 135–150°. The angles nearest to the rear are used.
            let angle: Float = (side ? 110 - 90 : 150 - 90) * .pi / 180
            return SIMD4(cos(angle), 0, sin(angle) / 0.7071, 0)
        }
        return side ? SIMD4(0.7071, 0, 0.7071, 0) : SIMD4(0, 0, 1, 0)
    }
    private func mirrored(_ g: SIMD4<Float>) -> SIMD4<Float> { SIMD4(g.y, g.x, g.w, g.z) }

    /// Share of each channel in front left, front right, rear left, rear right.
    private func route() {
        let half: Float = 0.7071
        // One rear speaker cannot tell left from right, so the speaker on that side quietly plays the rear channels too, only as a hint of the side.
        let single = rears == 1
        let split = format == .surround71 || format == .atmos
        for c in 0..<channels {
            var g = SIMD4<Float>.zero
            switch labels[c] {
            case kAudioChannelLabel_Left: g.x = 1
            case kAudioChannelLabel_Right: g.y = 1
            case kAudioChannelLabel_Center: g.x = 1.2 * voice; g.y = 1.2 * voice   // 4.6 dB louder than one channel split in two, for clear voices
            case kAudioChannelLabel_LFEScreen: g = SIMD4(0.6, 0.6, 0.5, 0.5) // the rear speaker also gets the front bass, so it is the main subwoofer
            // Next to separate back channels these stand at the sides: heard half from the front, half from the rear.
            case kAudioChannelLabel_LeftSurround, kAudioChannelLabel_LeftSurroundDirect: g = behind(split, single)
            case kAudioChannelLabel_RightSurround, kAudioChannelLabel_RightSurroundDirect: g = mirrored(behind(split, single))
            case kAudioChannelLabel_RearSurroundLeft: g = behind(false, single)
            case kAudioChannelLabel_RearSurroundRight: g = mirrored(behind(false, single))
            case kAudioChannelLabel_CenterSurround: g.z = half; g.w = half
            case kAudioChannelLabel_VerticalHeightLeft: g.x = half
            case kAudioChannelLabel_VerticalHeightRight: g.y = half
            case kAudioChannelLabel_LeftTopMiddle: g.x = 0.5; g.z = 0.5
            case kAudioChannelLabel_RightTopMiddle: g.y = 0.5; g.w = 0.5
            case kAudioChannelLabel_LeftTopRear: g = behind(false, single) * half
            case kAudioChannelLabel_RightTopRear: g = mirrored(behind(false, single)) * half
            default: break
            }
            if rears == 0 { g = SIMD4(g.x + g.z * half, g.y + g.w * half, 0, 0) }
            for k in 0..<4 { to[c * 4 + k] = g[k] }
        }
    }

    /// One frame; t goes from 0 to 1 within a buffer, so routing changes are smooth.
    @inline(__always)
    func fold(_ frame: UnsafePointer<Float>, _ count: Int, _ t: Float) -> SIMD4<Float> {
        var sum = SIMD4<Float>.zero
        for c in 0..<min(count, channels) {
            let x = frame[c]
            if x == 0 { continue }
            let a = from + c * 4, b = to + c * 4
            let g = SIMD4(a[0], a[1], a[2], a[3]), h = SIMD4(b[0], b[1], b[2], b[3])
            sum += (g + (h - g) * t) * x
        }
        // The bass of the front pair also plays on the rear speaker: it has no direction, and that is where the subwoofer stands.
        let bass = low.process((sum.x + sum.y) * 0.5)
        if rears > 0 { sum.z += bass; sum.w += bass }
        // Together the channels can be louder than one speaker can carry: turn all down at once to keep the balance.
        envelope = max(abs(sum.x), abs(sum.y), abs(sum.z + sum.w) * 0.7071, envelope * release)
        return envelope > 1 ? sum / envelope : sum
    }
}

/// Second-order filter (formulas from the Audio EQ Cookbook).
final class Biquad {
    private let b0: Float, b1: Float, b2: Float, a1: Float, a2: Float
    private var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0

    init(lowPass f: Double, rate: Double) {
        let w = 2 * Double.pi * f / rate, alpha = sin(w) / 2.0.squareRoot(), a0 = 1 + alpha
        b0 = Float((1 - cos(w)) / 2 / a0); b1 = 2 * b0; b2 = b0
        a1 = Float(-2 * cos(w) / a0); a2 = Float((1 - alpha) / a0)
    }

    /// Changes everything below f by the given number of decibels and leaves the rest alone.
    init(lowShelf f: Double, db: Double, rate: Double) {
        let a = pow(10, db / 40), w = 2 * Double.pi * f / rate, c = cos(w), k = 2 * a.squareRoot() * sin(w) / 2.0.squareRoot()
        let a0 = (a + 1) + (a - 1) * c + k
        b0 = Float(a * ((a + 1) - (a - 1) * c + k) / a0)
        b1 = Float(2 * a * ((a - 1) - (a + 1) * c) / a0)
        b2 = Float(a * ((a + 1) - (a - 1) * c - k) / a0)
        a1 = Float(-2 * ((a - 1) + (a + 1) * c) / a0)
        a2 = Float(((a + 1) + (a - 1) * c - k) / a0)
    }

    @inline(__always)
    func process(_ x: Float) -> Float {
        let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        x2 = x1; x1 = x; y2 = y1; y1 = abs(y) < 1e-15 ? 0 : y
        return y
    }
}

/// Leaves deep bass shared by both sides to the rear speaker, but lets a side speaker play it in full when it belongs to that side.
final class BassShare {
    private let shelf: Biquad, lowOwn: Biquad, lowOther: Biquad
    private let attack: Float, release: Float
    private var own: Float = 0, other: Float = 0

    init(rate: Double) {
        shelf = Biquad(lowShelf: SurroundMix.bassLimit, db: -8, rate: rate)
        lowOwn = Biquad(lowPass: SurroundMix.bassLimit, rate: rate)
        lowOther = Biquad(lowPass: SurroundMix.bassLimit, rate: rate)
        attack = Float(1 - exp(-1 / (0.015 * rate)))
        release = Float(1 - exp(-1 / (0.25 * rate)))
    }

    /// x: what this speaker plays, opposite: the same for the other side.
    @inline(__always)
    func process(_ x: Float, opposite: Float) -> Float {
        let a = lowOwn.process(x), b = lowOther.process(opposite)
        own += (a * a - own) * (a * a > own ? attack : release)
        other += (b * b - other) * (b * b > other ? attack : release)
        // From 2 dB louder than the other side the bass starts to return, from 6 dB it is all here.
        let t = max(0, min(1, ((own - other) / (own + other + 1e-9) - 0.2) / 0.4))
        return x + (shelf.process(x) - x) * (1 - t * t * (3 - 2 * t))
    }
}

/// The virtual device that apps play into. Its input returns the same channels.
enum SurroundDevice {
    static let page = URL(string: "https://existential.audio/blackhole/")!
    /// Apple's order for 7.1.4.
    static let order: [AudioChannelLabel] = [
        kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center, kAudioChannelLabel_LFEScreen,
        kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround, kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_RearSurroundRight,
        kAudioChannelLabel_VerticalHeightLeft, kAudioChannelLabel_VerticalHeightRight, kAudioChannelLabel_LeftTopRear, kAudioChannelLabel_RightTopRear,
    ]

    static func isVirtual(_ uid: String?) -> Bool { uid?.hasPrefix("BlackHole") ?? false }

    static func find() -> AudioObjectID? {
        readIDs(systemObject, address(kAudioHardwarePropertyDevices)).first {
            isVirtual(readString($0, kAudioDevicePropertyDeviceUID)) && channels($0) >= 6
        }
    }

    static func channels(_ id: AudioObjectID) -> Int {
        guard let stream = readIDs(id, address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)).first else { return 0 }
        return Int(readValue(stream, address(kAudioStreamPropertyVirtualFormat), AudioStreamBasicDescription())?.mChannelsPerFrame ?? 0)
    }

    /// Makes the device a 7.1.4 speaker system at 48 kHz and full volume, like Configure Speakers in Audio MIDI Setup.
    /// Returns what each channel really is afterwards.
    static func prepare(_ id: AudioObjectID) -> [AudioChannelLabel] {
        let count = channels(id), out = kAudioObjectPropertyScopeOutput
        let wanted = (0..<count).map { $0 < order.count ? order[$0] : kAudioChannelLabel_Unknown }
        if layout(id) != wanted {
            let offset = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions)!
            let size = offset + count * MemoryLayout<AudioChannelDescription>.stride
            let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
            defer { raw.deallocate() }
            raw.initializeMemory(as: UInt8.self, repeating: 0, count: size)
            let head = raw.assumingMemoryBound(to: AudioChannelLayout.self)
            head.pointee.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions
            head.pointee.mNumberChannelDescriptions = UInt32(count)
            let list = (raw + offset).assumingMemoryBound(to: AudioChannelDescription.self)
            for i in 0..<count { list[i].mChannelLabel = wanted[i] }
            var a = address(kAudioDevicePropertyPreferredChannelLayout, out)
            AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(size), raw)
        }
        var a = address(kAudioDevicePropertyNominalSampleRate)
        var rate = Float64(48000)
        if nominalRate(id) != rate {
            AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<Float64>.size), &rate)
            for _ in 0..<20 where nominalRate(id) != rate { usleep(50_000) }
        }
        var volume = Float32(1), mute = UInt32(0)
        a = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, out)
        AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &volume)
        a = address(kAudioDevicePropertyMute, out)
        AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &mute)
        return layout(id)
    }

    /// Channel labels as apps see them; empty if the device describes them in another way.
    static func layout(_ id: AudioObjectID) -> [AudioChannelLabel] {
        var a = address(kAudioDevicePropertyPreferredChannelLayout, kAudioObjectPropertyScopeOutput), size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size >= UInt32(MemoryLayout<AudioChannelLayout>.size) else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw) == noErr else { return [] }
        let head = raw.assumingMemoryBound(to: AudioChannelLayout.self).pointee
        guard head.mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelDescriptions else { return [] }
        let list = (raw + MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions)!).assumingMemoryBound(to: AudioChannelDescription.self)
        return (0..<Int(head.mNumberChannelDescriptions)).map { list[$0].mChannelLabel }
    }

    static var output: AudioObjectID {
        get { readValue(systemObject, address(kAudioHardwarePropertyDefaultOutputDevice), unknownObject) ?? unknownObject }
        set {
            var id = newValue, a = address(kAudioHardwarePropertyDefaultOutputDevice)
            AudioObjectSetPropertyData(systemObject, &a, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &id)
        }
    }
}
