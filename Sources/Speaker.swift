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
    case auto, left, right, mono, stereo
    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: "By position"
        case .left: "Left"
        case .right: "Right"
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
        case .auto:
            let d = s.position.distance(to: listener)
            return d < 0.05 ? 0 : max(-1, min(1, (s.position.x - listener.x) / d * 1.5))
        }
    }

    static func mix(_ s: Speaker, _ listener: Point) -> SpeakerOutput.Mix {
        if s.channel == .stereo { return .stereo }
        let p = pan(s, listener)
        return .mono((1 - p) / 2, (1 + p) / 2)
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

    /// Actual speaker latency: reported Bluetooth latency is too low, measuring against the Mac speakers is more accurate.
    static func realLatency(_ speakers: [Speaker], reported: [String: Double]) -> [String: Double] {
        let mac = speakers.first { $0.kind == .builtIn }?.calibration ?? 0
        var result = reported
        for s in speakers where mac > 0 { if let own = reported[s.uid] { result[s.uid] = max(own, own + mac - s.calibration) } }
        return result
    }

    /// Closer speakers are quieter, so all sound equally loud to the listener.
    static func distanceGain(_ s: Speaker, among all: [Speaker], listener: Point) -> Double {
        let far = all.map { max(0.3, $0.position.distance(to: listener)) }.max() ?? 1
        return max(0.3, s.position.distance(to: listener)) / far
    }
}
