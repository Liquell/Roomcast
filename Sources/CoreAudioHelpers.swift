import CoreAudio
import AudioToolbox
import Foundation

struct AudioError: LocalizedError {
    let text: String
    var errorDescription: String? { text }
}

func check(_ status: OSStatus, _ what: String) throws {
    if status != noErr { throw AudioError(text: "\(what): error \(status)") }
}

let systemObject = AudioObjectID(kAudioObjectSystemObject)
let unknownObject = AudioObjectID(kAudioObjectUnknown)

func address(_ selector: AudioObjectPropertySelector,
             _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func readValue<T>(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ initial: T) -> T? {
    var a = addr
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(id, &a, 0, nil, &size, $0) }
    return status == noErr ? value : nil
}

func readString(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var a = address(selector)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(id, &a, 0, nil, &size, $0) }
    guard status == noErr, let value else { return nil }
    return value.takeRetainedValue() as String
}

func readIDs(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> [AudioObjectID] {
    var a = addr
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &ids) == noErr else { return [] }
    return ids
}

func nominalRate(_ id: AudioObjectID) -> Double {
    readValue(id, address(kAudioDevicePropertyNominalSampleRate), Float64(0)) ?? 0
}

func processObject(_ pid: pid_t) -> AudioObjectID? {
    var pid = pid
    var object = unknownObject
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    var a = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
    let status = AudioObjectGetPropertyData(systemObject, &a, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
    return status == noErr && object != unknownObject ? object : nil
}

/// The Mac's clock in seconds, shared by all audio devices.
enum HostClock {
    private static let scale: Double = {
        var t = mach_timebase_info_data_t()
        mach_timebase_info(&t)
        return Double(t.numer) / Double(t.denom) / 1e9
    }()
    static func prepare() { _ = scale }
    static func seconds(_ ticks: UInt64) -> Double { Double(ticks) * scale }
    static var now: Double { seconds(mach_absolute_time()) }
    static func seconds(_ stamp: AudioTimeStamp) -> Double {
        stamp.mFlags.contains(.hostTimeValid) ? seconds(stamp.mHostTime) : now
    }
}

struct OutputDevice: Identifiable, Hashable {
    enum Kind: String, Codable { case bluetooth, builtIn, wired, other }
    let id: AudioObjectID
    let uid: String
    let name: String
    let kind: Kind
    let isHarman: Bool
    let rate: Double
    /// Latency reported by the device itself, in seconds.
    let latency: Double
    /// Shared by identical speakers; nil if the device does not report it.
    var model: String? = nil
}

func outputDevices() -> [OutputDevice] {
    let out = kAudioObjectPropertyScopeOutput
    return readIDs(systemObject, address(kAudioHardwarePropertyDevices)).compactMap { id in
        let streams = readIDs(id, address(kAudioDevicePropertyStreams, out))
        let transport = readValue(id, address(kAudioDevicePropertyTransportType), UInt32(0)) ?? 0
        guard let stream = streams.first, transport != kAudioDeviceTransportTypeAggregate,
              let uid = readString(id, kAudioDevicePropertyDeviceUID), !SurroundDevice.isVirtual(uid) else { return nil }
        let rate = nominalRate(id)
        let frames = (readValue(id, address(kAudioDevicePropertyLatency, out), UInt32(0)) ?? 0)
            + (readValue(stream, address(kAudioStreamPropertyLatency), UInt32(0)) ?? 0)
        let name = readString(id, kAudioObjectPropertyName) ?? uid
        let isBluetooth = transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
        // A speaker in the headphone jack also reports the built-in transport, but it stands elsewhere in the room.
        let source = readValue(id, address(kAudioDevicePropertyDataSource, out), UInt32(0)) ?? 0
        let isJack = uid == "BuiltInHeadphoneOutputDevice" || source == 0x6864_706E /* hdpn */ || source == 0x6573_706B /* espk */
        let model = readString(id, kAudioDevicePropertyModelUID)
        return OutputDevice(
            id: id, uid: uid, name: name,
            kind: isBluetooth ? .bluetooth : transport == kAudioDeviceTransportTypeBuiltIn ? (isJack ? .wired : .builtIn) : .other,
            // "23 57" is the Go + Play Bluetooth code, so this works even if the speaker was renamed.
            isHarman: model == "23 57" || name.uppercased().hasPrefix("HK "),
            rate: rate, latency: rate > 0 ? Double(frames) / rate : 0, model: model?.isEmpty == false ? model : nil)
    }
}

struct InputDevice: Identifiable, Hashable {
    let id: AudioObjectID
    let uid: String
    let name: String
    let isPhone: Bool
    let rate: Double
    let latency: Double
}

/// Microphones available for broadcasting, iPhone first. Bluetooth is skipped: a speaker's own mic would switch it to call mode.
func inputDevices() -> [InputDevice] {
    let scope = kAudioObjectPropertyScopeInput
    let list: [InputDevice] = readIDs(systemObject, address(kAudioHardwarePropertyDevices)).compactMap { id in
        let transport = readValue(id, address(kAudioDevicePropertyTransportType), UInt32(0)) ?? 0
        guard let stream = readIDs(id, address(kAudioDevicePropertyStreams, scope)).first,
              ![kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE].contains(transport),
              let uid = readString(id, kAudioDevicePropertyDeviceUID), !SurroundDevice.isVirtual(uid) else { return nil }
        let name = readString(id, kAudioObjectPropertyName) ?? uid
        let rate = nominalRate(id)
        let frames = (readValue(id, address(kAudioDevicePropertyLatency, scope), UInt32(0)) ?? 0)
            + (readValue(stream, address(kAudioStreamPropertyLatency), UInt32(0)) ?? 0)
        let phone = [kAudioDeviceTransportTypeContinuityCaptureWired, kAudioDeviceTransportTypeContinuityCaptureWireless].contains(transport)
            || name.localizedCaseInsensitiveContains("iphone")
        return InputDevice(id: id, uid: uid, name: name, isPhone: phone, rate: rate, latency: rate > 0 ? Double(frames) / rate : 0)
    }
    return list.filter(\.isPhone) + list.filter { !$0.isPhone }
}

/// A smaller buffer means less delay. Only affects this app.
func setBuffer(_ id: AudioObjectID, _ frames: UInt32) {
    let range = readValue(id, address(kAudioDevicePropertyBufferFrameSizeRange), AudioValueRange()) ?? AudioValueRange()
    var value = max(frames, UInt32(range.mMinimum))
    var a = address(kAudioDevicePropertyBufferFrameSize)
    AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
}
