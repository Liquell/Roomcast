import Foundation

struct Point: Codable, Equatable {
    var x = 0.0      // metres, positive to the right
    var y = 0.0      // metres, positive to the front
    func distance(to p: Point) -> Double { hypot(x - p.x, y - p.y) }
}

enum Room {
    static let width = 6.0, height = 4.5
    static func clamp(_ p: Point) -> Point {
        Point(x: min(max(p.x, -width / 2 + 0.25), width / 2 - 0.25), y: min(max(p.y, -height / 2 + 0.25), height / 2 - 0.25))
    }
}

enum Channel: String, Codable, CaseIterable, Identifiable {
    case auto, left, right, rear, mono, stereo
    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: "By position"
        case .left: "Left"
        case .right: "Right"
        case .rear: "Rear"
        case .mono: "Both (mono)"
        case .stereo: "Stereo"
        }
    }
}

struct Speaker: Codable, Identifiable, Equatable {
    var uid: String
    var name: String
    var kind: OutputDevice.Kind
    var enabled = false
    var position = Point()
    var volume = 1.0
    var muted = false
    var channel = Channel.auto
    var trimMs = 0.0             // manual trim
    var calibration = 0.0        // s, measured with the microphone
    var calibratedDistance = 0.0 // m, distance when measured; later only the change counts
    var loudness: Double?        // measured with the microphone, scaled to 1 m; nil if not measured
    var tone: Tone?              // own tone on top of the shared one
    var room: [RoomBand]?        // filters from the room measurement
    var model: String?           // identical speakers share one level
    var id: String { uid }
}

struct MicSettings: Codable, Equatable {
    var uid: String?             // nil: the first iPhone found
    var gain = 0.5
    var extraMs = 0.0
    /// All speakers at once, or each as fast as possible.
    var together = true
}

/// Turns the room layout into channels, delays and volume.
enum Placement {
    static let soundSpeed = 343.0

    /// -1 left, 0 centre, 1 right. From 42° to the side, a speaker plays only its own channel.
    static func pan(_ s: Speaker, _ listener: Point) -> Double {
        switch s.channel {
        case .left: return -1
        case .right: return 1
        case .mono, .stereo: return 0
        case .auto, .rear:
            let d = s.position.distance(to: listener)
            return d < 0.05 ? 0 : max(-1, min(1, (s.position.x - listener.x) / d * 1.5))
        }
    }

    /// Rear sound arrives slightly later, so voices and lead instruments still seem to come from the front.
    static let rearDelay = 0.006

    /// Speakers that play the rear channel: chosen by hand, or more than 30° behind the listener.
    /// By position it only applies while something else plays in front.
    static func rears(_ speakers: [Speaker], _ listener: Point) -> Set<String> {
        func behind(_ s: Speaker) -> Bool {
            let d = s.position.distance(to: listener)
            return s.channel == .auto && d > 0.05 && (listener.y - s.position.y) / d > 0.5
        }
        let front = speakers.contains { $0.channel != .rear && !behind($0) }
        return Set(speakers.filter { $0.channel == .rear || (front && behind($0)) }.map(\.uid))
    }

    static func mix(_ s: Speaker, _ listener: Point) -> SpeakerOutput.Mix {
        if s.channel == .stereo { return .stereo }
        let p = pan(s, listener)
        return .mono((1 - p) / 2, (1 + p) / 2)
    }

    /// Share of the rear left and right channels: one speaker right behind plays both, a pair splits them.
    static func backMix(_ s: Speaker, _ listener: Point) -> (l: Float, r: Float) {
        let angle = (pan(s, listener) + 1) / 4 * .pi
        return (Float(cos(angle)), Float(sin(angle)))
    }

    /// Delay of each speaker in seconds; the smallest is 0.
    static func delays(_ speakers: [Speaker], latency: [String: Double], listener: Point) -> [String: Double] {
        var raw: [String: Double] = [:]
        for s in speakers {
            let distance = s.position.distance(to: listener)
            raw[s.uid] = s.calibration + s.trimMs / 1000 - (latency[s.uid] ?? 0) + (s.calibratedDistance - distance) / soundSpeed
        }
        let least = raw.values.min() ?? 0
        return raw.mapValues { min(1.2, $0 - least) }
    }

    /// Folds measured lags into the calibration. With weight 1/n on round n the result is the average of all rounds.
    static func aligned(_ speakers: [Speaker], lags: [String: Double], weight: Double, listener: Point) -> [Speaker] {
        let latest = lags.values.max() ?? 0
        return speakers.map { old in
            guard let lag = lags[old.uid] else { return old }
            var s = old
            let distance = s.position.distance(to: listener)
            // The current delay with its trims becomes the measured one, plus the difference.
            s.calibration += s.trimMs / 1000 + (s.calibratedDistance - distance) / soundSpeed + (latest - lag) * weight
            s.trimMs = 0
            s.calibratedDistance = distance
            return s
        }
    }

    /// Actual speaker latency: reported Bluetooth latency is too low, measuring against a wired output is more accurate.
    static func realLatency(_ speakers: [Speaker], reported: [String: Double]) -> [String: Double] {
        let mac = speakers.first { $0.kind == .builtIn || $0.kind == .wired }?.calibration ?? 0
        var result = reported
        for s in speakers where mac > 0 { if let own = reported[s.uid] { result[s.uid] = max(own, own + mac - s.calibration) } }
        return result
    }

    /// Makes speakers equally loud to the listener by turning the louder ones down, by 40 dB at most.
    /// Identical speakers always share one level: between them distance changes the volume naturally, and small
    /// measured differences come from the room. Unmeasured speakers count as average.
    static func balance(_ speakers: [Speaker], listener: Point) -> [String: Double] {
        func average(_ v: [Double]) -> Double { exp(v.map { log($0) }.reduce(0, +) / Double(v.count)) }
        let groups = Dictionary(grouping: speakers) { $0.model ?? $0.uid }
        // One value per group, so a pair does not outweigh a single speaker.
        let own = groups.mapValues { $0.compactMap(\.loudness).filter { $0 > 0 } }.filter { !$0.value.isEmpty }.mapValues(average)
        let typical = own.isEmpty ? 1 : average(Array(own.values))
        let heard = groups.mapValues { average($0.map { 1 / reach($0, listener) }) }
        let level = Dictionary(uniqueKeysWithValues: heard.map { ($0, $1 * (own[$0] ?? typical)) })
        let quietest = level.values.min() ?? 1
        return Dictionary(uniqueKeysWithValues: speakers.map { ($0.uid, max(0.01, quietest / level[$0.model ?? $0.uid]!)) })
    }

    /// Gives identical speakers the same slider position, the lowest one, so nothing gets louder.
    /// Models in `separate` were unlinked by hand and keep their own positions.
    static func matchVolumes(_ speakers: [Speaker], separate: Set<String> = []) -> [Speaker] {
        var list = speakers
        for group in Dictionary(grouping: speakers.filter { $0.enabled && $0.model != nil && !separate.contains($0.model!) }, by: \.model).values where group.count > 1 {
            let volume = group.map(\.volume).min()!
            for s in group { list[list.firstIndex { $0.uid == s.uid }!].volume = volume }
        }
        return list
    }

    /// Distance for volume; very close speakers are not treated as infinitely loud.
    static func reach(_ s: Speaker, _ listener: Point) -> Double { max(0.3, s.position.distance(to: listener)) }
}
