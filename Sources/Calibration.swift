// Speakers play a short signal in turn; the Mac's microphone measures when each one arrives.
import Accelerate
import CoreAudio
import Foundation

enum Chirp {
    static let length = 0.06      // s
    static let slot = 0.9         // time per speaker
    static let cycles = 4
    static func total(_ speakers: Int) -> Double { Double(speakers * cycles) * slot }

    static func value(_ t: Double) -> Double {
        guard t >= 0, t < length else { return 0 }
        let phase = 2 * Double.pi * (1500 * t + 4500 * t * t / (2 * length))
        return sin(phase) * (0.5 - 0.5 * cos(2 * Double.pi * t / length))
    }
}

enum Analyzer {
    /// Lag of each speaker in seconds. starts[k][c] is the expected moment in seconds from the start of the recording.
    static func lags(_ x: [Float], rate: Double, starts: [[Double]], names: [String]) throws -> [Double] {
        guard let top = x.map({ abs($0) }).max(), top > 0.00001 else {
            throw AudioError(text: "The microphone hears nothing. Check System Settings > Privacy & Security > Microphone")
        }
        let n = Int(Chirp.length * rate)
        let count = x.count - n
        guard count > 0 else { throw AudioError(text: "The microphone recording is too short") }
        let template = (0..<n).map { Float(Chirp.value(Double($0) / rate)) }
        var c = [Float](repeating: 0, count: count)
        vDSP_conv(x, 1, template, 1, &c, 1, vDSP_Length(count), vDSP_Length(n))
        c = c.map { abs($0) }
        let reach = Int(0.008 * rate)

        return try zip(starts, names).map { times, name in
            var found: [Double] = []
            for t in times {
                let from = Int(t * rate), to = Int((t + Chirp.slot - 0.05) * rate)
                guard from >= 0, to < count else { continue }
                let peak = (from..<to).max { c[$0] < c[$1] }!
                let typical = c[from..<to].sorted()[(to - from) / 2]
                guard c[peak] > typical * 10 else { continue }
                // Direct sound arrives before reflections from the walls.
                let first = (max(from + 1, peak - reach)...max(from + 1, peak)).first {
                    c[$0] >= c[peak] * 0.8 && c[$0] >= c[$0 - 1] && c[$0] >= c[$0 + 1]
                } ?? peak
                found.append(Double(first) / rate - t)
            }
            guard found.count >= 3 else { throw AudioError(text: "The microphone can barely hear “\(name)”. Turn it up or move the Mac closer") }
            let median = found.sorted()[found.count / 2]
            let spread = found.map { abs($0 - median) }.sorted()[found.count / 2]
            guard spread < 0.003 else { throw AudioError(text: "The measurement of “\(name)” is unstable. Try again in a quiet room") }
            return median
        }
    }
}

/// Records one microphone channel, tied to the Mac's clock.
final class Recorder {
    private let capacity: Int
    private let data: UnsafeMutablePointer<Float>
    private(set) var count = 0
    private(set) var startHost = 0.0
    private var procID: AudioDeviceIOProcID?
    private let device: AudioObjectID
    let rate: Double

    init(device: AudioObjectID, seconds: Double) {
        self.device = device
        let r = nominalRate(device)
        rate = r > 0 ? r : 48000
        capacity = Int(seconds * rate)
        data = .allocate(capacity: capacity)
        data.initialize(repeating: 0, count: capacity)
    }
    deinit { stop(); data.deallocate() }

    func start() throws {
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, device, nil) { [unowned self] _, input, time, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard let buffer = list.first, let src = buffer.mData?.assumingMemoryBound(to: Float.self) else { return }
            if self.count == 0 { self.startHost = HostClock.seconds(time.pointee) }
            let ch = max(1, Int(buffer.mNumberChannels))
            let frames = min(Int(buffer.mDataByteSize) / 4 / ch, self.capacity - self.count)
            for i in 0..<max(0, frames) { self.data[self.count + i] = src[i * ch] }
            self.count += max(0, frames)
        }, "Microphone")
        try check(AudioDeviceStart(device, procID), "Starting the microphone")
    }

    func stop() {
        guard let procID else { return }
        AudioDeviceStop(device, procID)
        AudioDeviceDestroyIOProcID(device, procID)
        self.procID = nil
    }

    var samples: [Float] { Array(UnsafeBufferPointer(start: data, count: count)) }
}

/// The Mac's own microphone: a speaker's mic would switch it to call mode.
func builtInMicrophone() -> AudioObjectID? {
    readIDs(systemObject, address(kAudioHardwarePropertyDevices)).first { id in
        readValue(id, address(kAudioDevicePropertyTransportType), UInt32(0)) == kAudioDeviceTransportTypeBuiltIn
            && !readIDs(id, address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)).isEmpty
    }
}

/// Blocks the thread; do not call on the main one. Speakers must already have testSlot 0, 1, 2…
func measureLags(_ timeline: Timeline, names: [String]) throws -> [Double] {
    guard let mic = builtInMicrophone() else { throw AudioError(text: "Mac microphone not found. Open the laptop lid") }
    let total = Chirp.total(names.count)
    let recorder = Recorder(device: mic, seconds: total + 6)
    try recorder.start()
    defer { recorder.stop(); timeline.setTest(.none) }
    for _ in 0..<60 where recorder.count == 0 { usleep(50_000) }
    guard recorder.count > 0 else { throw AudioError(text: "The microphone did not start") }
    timeline.setTest(.chirp, slots: names.count)
    let begin = timeline.testStart
    let beginHost = timeline.host(of: begin)
    Thread.sleep(forTimeInterval: total + 1.2)
    recorder.stop()
    let starts = names.indices.map { k in
        (0..<Chirp.cycles).map { c in beginHost - recorder.startHost + Double(c * names.count + k) * Chirp.slot }
    }
    return try Analyzer.lags(recorder.samples, rate: recorder.rate, starts: starts, names: names)
}
