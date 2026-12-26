import AVFoundation
import CoreAudio
import Foundation

/// Speed deviation in ppm for each 100 ms window of a 1000 Hz tone.
func speedDeviations(_ x: [Float], rate: Double) -> [Double] {
    let n = Int(rate / 10)
    let phases = (0..<(x.count / n)).map { w in tonePhase(x, from: w * n, count: n, rate: rate) { Double($0) / rate } }
    return zip(phases, phases.dropFirst()).map { a, b in wrap(b - a) / (2 * .pi * 100) * 1e6 }
}
private func wrap(_ d: Double) -> Double { atan2(sin(d), cos(d)) }
private func tonePhase(_ x: [Float], from: Int, count: Int, rate: Double, time: (Int) -> Double) -> Double {
    var re = 0.0, im = 0.0
    for i in from..<from + count { let a = 2 * Double.pi * 1000 * time(i); re += Double(x[i]) * cos(a); im -= Double(x[i]) * sin(a) }
    return atan2(im, re)
}

private final class Buffers {
    let list = AudioBufferList.allocate(maximumBuffers: 1)
    let data: UnsafeMutablePointer<Float>
    init(_ frames: Int) {
        data = .allocate(capacity: frames * 2)
        data.initialize(repeating: 0, count: frames * 2)
        list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: data)
    }
    deinit { data.deallocate(); free(list.unsafeMutablePointer) }
}

func selfTest(live: Bool) -> Int32 {
    var failures = 0
    func expect(_ ok: Bool, _ name: String) { print(ok ? "OK  " : "FAIL", name); if !ok { failures += 1 } }

    // Three devices with different sample rates and inaccurate clocks play the same tone.
    let timeline = Timeline(rate: 48000, host: 0)
    let specs = [(rate: 44100.0, ppm: 0.0, delay: 0.080), (rate: 44100.0, ppm: 20.0, delay: 0.080), (rate: 48000.0, ppm: -90.0, delay: 0.205)]
    let outs = specs.map { SpeakerOutput(timeline: timeline, rate: $0.rate) }
    outs[0].mix = .mono(1, 0); outs[1].mix = .mono(0, 1); outs[2].mix = .stereo
    outs[2].gain = 0.5
    for (o, s) in zip(outs, specs) { o.setDelay(s.delay) }
    let input = Buffers(512), output = Buffers(512)
    var clock = 0, played = [0, 0, 0]
    var left: [[Float]] = [[], [], []], right = left, starts: [[Double]] = [[], [], []]
    var time = 0.0
    while time < 60 {
        while Double(clock) / 48000 <= time - 0.0107 {
            for i in 0..<512 {
                let v = Float(sin(2 * .pi * 1000 * Double(clock + i) / 48000) * 0.5)
                input.data[i * 2] = v; input.data[i * 2 + 1] = -v * 0.5
            }
            timeline.write(input.list[0], host: Double(clock) / 48000)
            clock += 512
        }
        for k in 0..<3 {
            let real = specs[k].rate * (1 + specs[k].ppm / 1e6)
            while Double(played[k]) / real <= time + 0.012 {
                let host = Double(played[k]) / real
                outs[k].render(output.list, host: host)
                starts[k].append(host)
                for i in 0..<512 { left[k].append(output.data[i * 2]); right[k].append(output.data[i * 2 + 1]) }
                played[k] += 512
            }
        }
        time += 0.001
    }
    func level(_ x: [Float]) -> Float { x.dropFirst(x.count / 2).map { abs($0) }.max() ?? 0 }
    expect(abs(level(left[0]) - 0.5) < 0.005 && abs(level(right[0]) - 0.5) < 0.005, "left speaker plays only the left channel")
    expect(abs(level(left[1]) - 0.25) < 0.005 && abs(level(right[1]) - 0.25) < 0.005, "right speaker plays only the right channel")
    expect(abs(level(left[2]) - 0.25) < 0.005 && abs(level(right[2]) - 0.125) < 0.005, "stereo and separate volume on the third")
    for k in 0..<3 {
        let real = specs[k].rate * (1 + specs[k].ppm / 1e6)
        let x = Array(left[k].dropFirst(Int(real * 40)))
        let worst = speedDeviations(x, rate: real).map { abs($0) }.max() ?? 1e9
        expect(worst < 60, "device \(k + 1): steady tempo, deviation up to \(Int(worst)) ppm")
        // The tone's phase at the end shows whether the right moment is playing.
        let n = Int(real / 10), from = left[k].count - n
        let phase = tonePhase(left[k], from: from, count: n, rate: real) { Double($0) / real - specs[k].delay }
        let ms = wrap(phase + (k == 1 ? .pi : 0) + .pi / 2) / (2 * .pi)
        expect(abs(ms) < 0.05 && outs[k].underruns == 0 && outs[k].jumps == 0, "device \(k + 1): sync error \(String(format: "%.3f", ms)) ms")
    }

    // Microphone with a different sample rate and an inaccurate clock over silence, volume 50%
    let quiet = Timeline(rate: 48000, host: 0), voice = Timeline(rate: 44100, host: 0)
    let speaker = SpeakerOutput(timeline: quiet, rate: 48000)
    speaker.setMic(voice)
    let voiceRate = 44100 * (1 + 60 / 1e6)
    var sent = 0, frame = 0, heard: [Float] = [], loud: Float = 0.4
    func speak(_ seconds: Double) {
        let stop = Double(frame) / 48000 + seconds
        while Double(frame) / 48000 < stop {
            let host = Double(frame) / 48000
            while Double(sent + 128) / voiceRate <= host - 0.006 {
                for i in 0..<512 { input.data[i] = 0 }
                for i in 0..<128 { let v = Float(sin(2 * .pi * 1000 * Double(sent + i) / voiceRate)) * loud; input.data[i * 2] = v; input.data[i * 2 + 1] = v }
                input.list[0].mDataByteSize = 128 * 8
                voice.write(input.list[0], host: Double(sent) / voiceRate)
                sent += 128
            }
            speaker.render(output.list, host: host)
            for i in 0..<512 { heard.append(output.data[i * 2]) }
            frame += 512
        }
    }
    speak(0.5)
    let need = speaker.mic!.need
    speaker.mic!.setDelay(need + 0.002)
    speaker.micGain = 0.5
    speak(0.2)
    let missed = speaker.mic!.underruns
    speak(40)
    expect(need < 0.025 && speaker.mic!.underruns == missed && speaker.mic!.jumps == 0, "microphone: no dropouts with a margin of \(String(format: "%.1f", need * 1000 + 2)) ms")
    let tail = Array(heard.suffix(48000))
    expect(abs(level(tail) - 0.2) < 0.005, "microphone: volume")
    let shift = wrap(tonePhase(tail, from: 0, count: 4800, rate: 48000) { Double(heard.count - tail.count + $0) / 48000 - need - 0.002 } + .pi / 2) / (2 * .pi)
    expect(abs(shift) < 0.05, "microphone: delay error \(String(format: "%.3f", shift)) ms")
    loud = 1; speaker.micGain = 3
    speak(1)
    expect(level(Array(heard.suffix(24000))) <= SpeakerOutput.micCeiling + 0.001, "microphone: volume is limited")
    speaker.setMic(nil)
    speak(0.1)
    expect(level(Array(heard.suffix(2048))) == 0, "microphone: turns off")

    // Layout
    let me = Point(x: 0, y: 0)
    var a = Speaker(uid: "a", name: "", kind: .bluetooth, position: Point(x: -2, y: 0))
    var b = Speaker(uid: "b", name: "", kind: .bluetooth, position: Point(x: 0, y: 1))
    expect(Placement.mix(a, me) == .mono(1, 0) && Placement.mix(b, me) == .mono(0.5, 0.5), "channel follows position")
    var d = Placement.delays([a, b], latency: ["a": 0.1, "b": 0.1], listener: me)
    expect(d["a"] == 0 && abs(d["b"]! - 1 / 343) < 1e-9, "closer speaker waits for the farther one")
    d = Placement.delays([a, b], latency: ["a": 0.12, "b": 0.01], listener: me)
    expect(abs(d["b"]! - 0.11 - 1 / 343) < 1e-9, "faster speakers wait for Bluetooth")
    a.calibration = 0.03; a.calibratedDistance = 2; b.calibratedDistance = 1
    d = Placement.delays([a, b], latency: [:], listener: me)
    expect(abs(d["a"]! - 0.03) < 1e-9 && d["b"] == 0, "distance is not counted twice after measuring")

    var macbook = Speaker(uid: "m", name: "", kind: .builtIn)
    macbook.calibration = 0.13
    let real = Placement.realLatency([a, macbook], reported: ["a": 0.12, "m": 0.02])
    expect(abs(real["a"]! - 0.22) < 1e-9 && real["m"] == 0.02, "actual Bluetooth latency from alignment")

    // Microphone measurement: echo, noise, known lags of three speakers
    var seed: UInt64 = 7
    func noise() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 33) / Double(1 << 31) * 2 - 1 }
    let truth = [0.310, 0.3473, 0.221]
    let times = (0..<3).map { k in (0..<Chirp.cycles).map { 0.35 + Double($0 * 3 + k) * Chirp.slot } }
    var x = (0..<Int((Chirp.total(3) + 1.5) * 48000)).map { _ in Float(0.004 * noise()) }
    for k in 0..<3 {
        for t in times[k] {
            for (extra, loud) in [(0.0, 0.05), (0.0037, 0.03)] {
                let s = Int((t + truth[k] + extra) * 48000)
                for i in 0..<3000 where s + i < x.count { x[s + i] += Float(Chirp.value((Double(s + i) / 48000) - t - truth[k] - extra) * loud) }
            }
        }
    }
    let names = ["1", "2", "3"]
    let lags = (try? Analyzer.lags(x, rate: 48000, starts: times, names: names)) ?? [0, 0, 0]
    let worst = zip(lags, truth).map { abs($0 - $1) * 1000 }.max()!
    expect(worst < 0.3, "measuring three speakers, error up to \(String(format: "%.3f", worst)) ms")
    let hush = (0..<x.count).map { _ in Float(0.004 * noise()) }
    expect((try? Analyzer.lags(hush, rate: 48000, starts: times, names: names)) == nil, "noise without a signal is rejected")

    // Volume: 6 dB between speakers over background noise and low rumble, which must not affect the result
    let slots = (0..<3).map { k in (0..<Noise.cycles).map { 0.35 + Double($0 * 3 + k) * Noise.slot } }
    func recording(_ loud: [Double], noise amount: Double) -> [Float] {
        var r = (0..<Int((Noise.total(3) + 1.5) * 48000)).map { i in Float(amount * noise() + 0.02 * sin(2 * .pi * 50 * Double(i) / 48000)) }
        for k in 0..<2 { for t in slots[k] {
            let s = Int((t + 0.3) * 48000)
            for i in 0..<Int(Noise.length * 48000) { r[s + i] += Noise.value(Double(i) / 48000) * Float(loud[k]) }
        } }
        return r
    }
    func levels(_ r: [Float]) -> [Double]? { try? Analyzer.levels(r, rate: 48000, starts: Array(slots.prefix(2)), quiet: slots[2], lag: 0.3, names: names) }
    let measured = levels(recording([0.4, 0.2], noise: 0.004)) ?? [1, 1]
    let decibels = 20 * log10(measured[0] / measured[1])
    expect(abs(decibels - 6.02) < 0.3, "measuring volume: \(String(format: "%.2f", decibels)) dB instead of 6.02")
    expect(levels(recording([0.4, 0], noise: 0.004)) == nil, "a silent speaker is rejected")
    let tone = Timeline(rate: 48000, host: 0)
    tone.testStart = 0; tone.testSlots = 3
    let own = (0..<Int(2.7 * 48000)).map { tone.testValue(TestSignal.noise.rawValue, slot: 1, at: Double($0)) ?? 9 }
    expect(own[..<43200].allSatisfy { $0 == 0 } && own[43200..<74400].contains { $0 > 0.1 } && own[74400...].allSatisfy { $0 == 0 } && level(own) < 0.5,
           "volume signal plays only in its own turn")

    a.loudness = nil; b.loudness = nil
    var g = Placement.balance([a, b], listener: me)
    expect(abs(g["a"]! - 1) < 1e-9 && abs(g["b"]! - 0.5) < 1e-9, "without a measurement volume follows distance")
    a.loudness = 0.4 * 2; b.loudness = 0.1 * 1   // a is 4 times louder where you sit
    g = Placement.balance([a, b], listener: me)
    expect(abs(g["a"]! - 0.25) < 1e-9 && abs(g["b"]! - 1) < 1e-9, "the louder speaker is turned down to the quieter one")
    a.position = Point(x: -4, y: 0)
    expect(abs(Placement.balance([a, b], listener: me)["a"]! - 0.5) < 1e-9, "moving a speaker updates its volume")
    let older = Data(#"{"uid":"a","name":"A","kind":"bluetooth","enabled":true,"position":{"x":1,"y":2},"volume":0.5,"muted":false,"channel":"auto","trimMs":0,"calibration":0.1,"calibratedDistance":1}"#.utf8)
    expect((try? JSONDecoder().decode(Speaker.self, from: older))?.volume == 0.5, "settings from 1.0 still load")

    // Rear channel
    a = Speaker(uid: "a", name: "", kind: .bluetooth, position: Point(x: -2, y: 0.1))
    b = Speaker(uid: "b", name: "", kind: .wired, position: Point(x: 0, y: -2))
    expect(Placement.rears([a, b], me) == ["b"] && Placement.rears([b], me).isEmpty, "a speaker behind you becomes the rear one")
    b.channel = .mono
    expect(Placement.rears([a, b], me).isEmpty, "a channel chosen by hand is kept")
    func rearLevel(_ f: Double, _ l: Float, _ r: Float) -> Float {
        let line = Timeline(rate: 48000, host: 0), o = SpeakerOutput(timeline: line, rate: 48000)
        o.mix = .mono(0.5, 0.5); o.rear = true; o.setDelay(0.03)
        var y: [Float] = []
        for n in 0..<90 {
            input.list[0].mDataByteSize = 512 * 8
            for i in 0..<512 { let v = Float(sin(2 * .pi * f * Double(n * 512 + i) / 48000)) * 0.5; input.data[i * 2] = v * l; input.data[i * 2 + 1] = v * r }
            line.write(input.list[0], host: Double(n * 512) / 48000)
            o.render(output.list, host: Double(n * 512) / 48000)
            for i in 0..<512 { y.append(output.data[i * 2]) }
        }
        return level(y) / 0.5
    }
    let rearL = rearLevel(1000, 1, 0), rearR = rearLevel(1000, 0, 1), centre = rearLevel(1000, 1, 1), bass = rearLevel(40, 1, 1), wide = rearLevel(1000, 1, -1)
    expect(abs(20 * log10(rearL / rearR)) < 1.5 && rearL > 0.5, "rear: left and right within 1.5 dB (\(rearL), \(rearR))")
    expect(abs(centre - 0.5) < 0.05 && bass > 0.9 && abs(wide - 1) < 0.02, "rear: centre \(centre), bass \(bass), ambience \(wide)")

    if live {   // silence on real speakers
        let devices = outputDevices().filter { $0.isHarman || $0.kind == .builtIn || $0.kind == .wired }
        let e = Engine()
        do {
            try e.start(source: .silence)
            let errors = e.sync(devices)
            Thread.sleep(forTimeInterval: 6)
            for r in e.outputs.values.sorted(by: { $0.device.name < $1.device.name }) {
                let o = r.output
                print("   \(r.device.name): \(Int(r.device.rate)) Hz, own latency \(Int(r.device.latency * 1000)) ms, callbacks \(o.callbacks), error \(String(format: "%.3f", o.errorMs)) ms, correction \(Int(o.correctionPPM)) ppm, jumps \(o.jumps)")
            }
            expect(errors.isEmpty && e.outputs.count == devices.count && e.outputs.values.allSatisfy { $0.output.callbacks > 100 && $0.output.jumps == 0 && abs($0.output.errorMs) < 1 },
                   "devices running at once: \(e.outputs.count)")
        } catch { expect(false, error.localizedDescription) }
        e.stop()
    }
    return failures == 0 ? 0 : 1
}

/// Captures a steady tone from afplay and measures its tempo on each speaker. The speakers stay silent.
/// open -n --stdout file "app" --args --speedtest
func speedTest() -> Int32 {
    setvbuf(stdout, nil, _IONBF, 0)
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("roomcast-tone.wav")
    let player = Process()
    do {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44100, channels: 1, interleaved: true)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100 * 60)!
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<Int(buffer.frameLength) { buffer.floatChannelData![0][i] = Float(sin(2 * .pi * 1000 * Double(i) / 44100) * 0.02) }
        try AVAudioFile(forWriting: file, settings: format.settings).write(from: buffer)
        player.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        player.arguments = [file.path]
        try player.run()
    } catch { print(error.localizedDescription); return 1 }
    defer { player.terminate(); try? FileManager.default.removeItem(at: file) }
    var object: AudioObjectID?
    for _ in 0..<40 where object == nil { usleep(100_000); object = processObject(player.processIdentifier) }
    guard let object else { print("afplay not found"); return 1 }

    let devices = outputDevices().filter { $0.isHarman || $0.kind == .builtIn }
    func run(_ seconds: Double) throws -> (Bool, [String]) {
        let e = Engine()
        defer { e.stop() }
        try e.start(source: .process(object))
        let errors = e.sync(devices)
        for r in e.outputs.values { r.output.silent = true; r.output.setDelay(Engine.headroom) }
        Thread.sleep(forTimeInterval: 1)
        for r in e.outputs.values {
            let n = Int(r.output.rate * seconds)
            r.output.recordSize = n
            r.output.record = .allocate(capacity: n)
        }
        Thread.sleep(forTimeInterval: seconds + 0.2)
        var heard = false, lines = errors.map { "\($0.key.suffix(12)): \($0.value)" }
        for r in e.outputs.values {
            let o = r.output, x = Array(UnsafeBufferPointer(start: o.record, count: o.recorded))
            let d = speedDeviations(x, rate: o.rate)
            heard = heard || (x.map { abs($0) }.max() ?? 0) > 0.001
            lines.append("\(r.device.name): tempo \(Int(d.min() ?? 0))…\(Int(d.max() ?? 0)) ppm, dropouts \(o.underruns), jumps \(o.jumps), error \(String(format: "%.3f", o.errorMs)) ms, correction \(Int(o.correctionPPM)) ppm")
        }
        lines.append("capture \(Int(e.timeline?.rate ?? 0)) Hz, resyncs \(e.timeline?.resyncs ?? 0)")
        return (heard, lines)
    }
    do {
        for _ in 0..<20 {   // wait for the user to allow capture
            if try run(0.5).0 { try run(12).1.forEach { print($0) }; return 0 }
        }
        print("No audio: permission not granted")
        return 2
    } catch { print(error.localizedDescription); return 1 }
}

/// Real iPhone microphone: whether each speaker has enough margin and how far it lags behind the Mac's microphone.
/// The voice is not sent to the speakers; the Mac speakers play a few short signals.
/// open -n --stdout file "app" --args --mictest
func micTest() -> Int32 {
    setvbuf(stdout, nil, _IONBF, 0)
    let asked = DispatchSemaphore(value: 0)
    var allowed = false
    AVCaptureDevice.requestAccess(for: .audio) { allowed = $0; asked.signal() }
    guard asked.wait(timeout: .now() + 90) == .success, allowed else { print("No microphone permission"); return 2 }
    guard let phone = inputDevices().first(where: \.isPhone) else { print("iPhone not found"); return 2 }
    print("\(phone.name): \(Int(phone.rate)) Hz, reported latency \(String(format: "%.1f", phone.latency * 1000)) ms")
    let devices = outputDevices().filter { $0.isHarman || $0.kind == .builtIn }
    let e = Engine()
    defer { e.stop() }
    do {
        try e.start(source: .silence)
        for (uid, error) in e.sync(devices) { print(uid, error) }
        try e.startMic(phone)
        for _ in 0..<150 where !(e.micTimeline?.live ?? false) { usleep(100_000) }
        guard e.micTimeline?.live == true else { print("iPhone is not sending audio"); return 2 }
        for r in e.outputs.values { r.output.silent = true }
        var total: ClosedRange<Double>?
        func run(_ seconds: Double) { for _ in 0..<Int(seconds * 15) { usleep(66_000); total = e.tuneMic(offsets: [:], extra: 0, gains: [:], latency: [:]) } }
        run(4)
        let before = e.outputs.mapValues { $0.output.mic?.underruns ?? 0 }
        run(25)
        for (uid, r) in e.outputs {
            guard let m = r.output.mic else { continue }
            print("\(r.device.name): margin \(String(format: "%.1f", r.floor * 1000)) ms, output \(Int(r.device.latency * 1000)) ms, dropouts in 25 s \(m.underruns - (before[uid] ?? 0)), jumps \(m.jumps), correction \(Int(m.correctionPPM)) ppm")
        }
        print("microphone gaps \(e.micTimeline?.resyncs ?? -1), level \(e.micPeak), total \(Int((total?.upperBound ?? 0) * 1000)) ms")
        e.stop()

        // Both microphones hear the same signal; the difference is the iPhone's hidden latency.
        try e.start(source: .silence)
        _ = e.sync(devices.filter { $0.kind == .builtIn })
        guard let timeline = e.timeline, let mac = builtInMicrophone() else { return 1 }
        let recorders = [mac, phone.id].map { Recorder(device: $0, seconds: 16) }
        for r in recorders { try r.start() }
        defer { recorders.forEach { $0.stop() } }
        for _ in 0..<150 where recorders.contains(where: { $0.count == 0 }) { usleep(100_000) }
        for r in e.outputs.values { r.output.testSlot = 0; r.output.setDelay(Engine.headroom) }
        timeline.setTest(.chirp, slots: 1)
        let begin = timeline.host(of: timeline.testStart)
        Thread.sleep(forTimeInterval: Chirp.total(1) + 1.5)
        for (r, name) in zip(recorders, ["Mac", "iPhone"]) {
            r.stop()
            let starts = [(0..<Chirp.cycles).map { begin - r.startHost + Double($0) * Chirp.slot }]
            do { print("\(name): signal heard after \(String(format: "%.1f", try Analyzer.lags(r.samples, rate: r.rate, starts: starts, names: [name])[0] * 1000)) ms") }
            catch { print("\(name): \(error.localizedDescription)") }
        }
        return 0
    } catch { print(error.localizedDescription); return 1 }
}
