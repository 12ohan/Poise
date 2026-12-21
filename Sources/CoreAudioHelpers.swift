import CoreAudio
import Foundation

enum CoreAudioError: LocalizedError {
    case osStatus(OSStatus, String)
    case noDefaultDevice
    case invalidProcessID
    case deviceNotAlive
    case missingAudioUnit
    case invalidAudioFormat

    var errorDescription: String? {
        switch self {
        case .osStatus(let s, let msg):
            return "\(msg) (OSStatus: \(s))"
        case .noDefaultDevice:
            return "Default audio output device not found."
        case .invalidProcessID:
            return "Could not resolve own process ID from Core Audio (kAudioObjectUnknown)."
        case .deviceNotAlive:
            return "Aggregate audio device did not become ready before timeout."
        case .missingAudioUnit:
            return "AVAudioEngine output audio unit not found."
        case .invalidAudioFormat:
            return "Invalid audio stream format."
        }
    }
}

func caCheck(_ status: OSStatus, _ msg: @autoclosure () -> String) throws {
    guard status == noErr else { throw CoreAudioError.osStatus(status, msg()) }
}

func getDefaultOutputDeviceID() throws -> AudioObjectID {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var deviceID = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    try caCheck(
        AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address,
            0, nil, &size, &deviceID
        ),
        "Failed to query default output device"
    )
    guard deviceID != kAudioObjectUnknown else { throw CoreAudioError.noDefaultDevice }
    return deviceID
}

private func copyDeviceCFStringProperty(
    _ deviceID: AudioObjectID,
    selector: AudioObjectPropertySelector,
    label: String
) throws -> String {
    var address = AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var size = UInt32(MemoryLayout<CFString?>.size)
    var cfString: Unmanaged<CFString>? = nil
    try withUnsafeMutablePointer(to: &cfString) { ptr in
        try caCheck(
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, ptr),
            label
        )
    }
    guard let result = cfString?.takeRetainedValue() else {
        throw CoreAudioError.osStatus(noErr, label + " (returned empty)")
    }
    return result as String
}

func getDeviceUID(_ deviceID: AudioObjectID) throws -> String {
    try copyDeviceCFStringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID, label: "Failed to get device UID")
}

func getDeviceName(_ deviceID: AudioObjectID) throws -> String {
    try copyDeviceCFStringProperty(deviceID, selector: kAudioDevicePropertyDeviceNameCFString, label: "Failed to get device name")
}

/// Returns the number of input audio buffers exposed by `deviceID` via
/// `kAudioDevicePropertyStreamConfiguration` on the input scope.
/// Output-only devices (such as the built-in 3.5 mm jack) return `0`;
/// duplex devices (BlackHole 2ch, USB DAC+mic, Bluetooth HFP) return `>= 1`.
func deviceInputBufferCount(_ deviceID: AudioObjectID) -> Int {
    deviceInputStreamChannelCounts(deviceID).count
}

/// Returns the per-buffer channel counts for `deviceID`'s input stream configuration.
func deviceInputStreamChannelCounts(_ deviceID: AudioObjectID) -> [UInt32] {
    guard deviceID != kAudioObjectUnknown else { return [] }
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyStreamConfiguration,
        mScope: kAudioObjectPropertyScopeInput,
        mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr,
          size >= UInt32(MemoryLayout<UInt32>.size)
    else { return [] }

    let raw = UnsafeMutableRawPointer.allocate(
        byteCount: Int(size),
        alignment: MemoryLayout<AudioBufferList>.alignment
    )
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, raw) == noErr else { return [] }
    let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
    return list.map { $0.mNumberChannels }
}

/// Reads the nominal sample rate (Hz) of `deviceID`, checking output scope first and falling
/// back to global scope. Returns `nil` if unavailable or non-positive.
func getDeviceNominalSampleRate(_ deviceID: AudioObjectID) -> Double? {
    guard deviceID != kAudioObjectUnknown else { return nil }
    for scope in [kAudioObjectPropertyScopeOutput, kAudioObjectPropertyScopeGlobal] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        if AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate) == noErr, rate > 0 {
            return rate
        }
    }
    return nil
}

/// Returns true if CoreAudio currently reports `kAudioDevicePropertyDeviceIsAlive != 0`.
func isAudioDeviceAlive(_ deviceID: AudioObjectID) -> Bool {
    guard deviceID != kAudioObjectUnknown else { return false }
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceIsAlive,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var alive: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &alive) == noErr else {
        return false
    }
    return alive != 0
}

/// Returns true if the given output device is the Mac's BUILT-IN SPEAKERS specifically.
/// The same hardware AudioObjectID is used for both the speakers and the 3.5mm headphone
/// jack on Apple Silicon Macs; we disambiguate via `kAudioDevicePropertyDataSource`,
/// which switches between the four-char codes 'ispk' (internal speakers) and
/// 'hdpn' (external headphones) when the user plugs/unplugs.
func outputIsBuiltinSpeaker(_ deviceID: AudioObjectID) -> Bool {
    // 1. Must be built-in transport.
    var transportAddr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyTransportType,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var transport: UInt32 = 0
    var transportSize = UInt32(MemoryLayout<UInt32>.size)
    guard AudioObjectGetPropertyData(deviceID, &transportAddr, 0, nil, &transportSize, &transport) == noErr,
          transport == kAudioDeviceTransportTypeBuiltIn
    else { return false }

    // 2. Read the current data source — 'ispk' = speakers, 'hdpn' = headphones.
    var sourceAddr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDataSource,
        mScope: kAudioObjectPropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain
    )
    var sourceID: UInt32 = 0
    var sourceSize = UInt32(MemoryLayout<UInt32>.size)
    let status = AudioObjectGetPropertyData(deviceID, &sourceAddr, 0, nil, &sourceSize, &sourceID)
    if status != noErr {
        // No data-source property → some built-in devices (older Macs, virtual) don't expose it.
        // In that case assume speakers — safer to bypass EQ than to apply headphone correction
        // to a device whose nature we can't confirm.
        return true
    }
    return sourceID == fourCharCode("ispk")
}

private func fourCharCode(_ s: String) -> UInt32 {
    var result: UInt32 = 0
    for char in s.utf8 { result = (result << 8) | UInt32(char) }
    return result
}

/// True if the device is the Mac's built-in audio currently routed to the 3.5mm headphone
/// jack — i.e. transport=BuiltIn AND data source='hdpn'.
func outputIsBuiltinHeadphoneJack(_ deviceID: AudioObjectID) -> Bool {
    var transportAddr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyTransportType,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var transport: UInt32 = 0
    var transportSize = UInt32(MemoryLayout<UInt32>.size)
    guard AudioObjectGetPropertyData(deviceID, &transportAddr, 0, nil, &transportSize, &transport) == noErr,
          transport == kAudioDeviceTransportTypeBuiltIn
    else { return false }

    var sourceAddr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDataSource,
        mScope: kAudioObjectPropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain
    )
    var sourceID: UInt32 = 0
    var sourceSize = UInt32(MemoryLayout<UInt32>.size)
    guard AudioObjectGetPropertyData(deviceID, &sourceAddr, 0, nil, &sourceSize, &sourceID) == noErr
    else { return false }

    return sourceID == fourCharCode("hdpn")
}

/// Look up our own process's AudioObjectID so we can exclude it from a global tap.
/// Without this, the muted tap would silence our own AVAudioEngine output → no audio at all.
func getOwnProcessAudioObjectID() -> AudioObjectID {
    var translateAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var myPID = ProcessInfo.processInfo.processIdentifier
    var myProcessObjectID = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let status = AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &translateAddress,
        UInt32(MemoryLayout<pid_t>.size), &myPID,
        &size, &myProcessObjectID
    )
    return status == noErr ? myProcessObjectID : kAudioObjectUnknown
}
