import CoreAudio
import Foundation

/// An audio device that can record.
public struct AudioInputDevice: Equatable, Sendable {
    public enum Transport: String, Sendable {
        case builtIn = "built-in"
        case bluetooth = "Bluetooth"
        case usb = "USB"
        case continuity = "Continuity"
        case virtual
        case other
    }

    /// The system's handle for the device; changes when the device reconnects.
    public var id: AudioObjectID
    /// Stays the same across restarts and reconnects: what a preference should remember.
    public var uid: String
    public var name: String
    public var transport: Transport

    /// For logs, e.g. "MacBook Pro Microphone, built-in".
    public var summary: String {
        transport == .other ? name : "\(name), \(transport.rawValue)"
    }
}

/// The input devices the system knows about. Reading this list needs no microphone permission.
public enum AudioInputDevices {
    public static func all() -> [AudioInputDevice] {
        var address = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size).compactMap(device)
    }

    /// The device the system records from unless told otherwise.
    public static var systemDefault: AudioInputDevice? {
        guard let id = defaultID else { return nil }
        return device(id)
    }

    public static func find(uid: String) -> AudioInputDevice? {
        all().first { $0.uid == uid }
    }

    /// The device to record from: the preferred one while it is connected, the system's default otherwise.
    public static func resolve(preferredUID: String?) -> AudioInputDevice? {
        if let preferredUID, let preferred = find(uid: preferredUID) { return preferred }
        return systemDefault
    }

    static var defaultID: AudioObjectID? {
        let id = number(system, kAudioHardwarePropertyDefaultInputDevice) ?? AudioObjectID(kAudioObjectUnknown)
        return id == kAudioObjectUnknown ? nil : id
    }

    // MARK: - Property access

    private static let system = AudioObjectID(kAudioObjectSystemObject)

    private static func address(
        _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func device(_ id: AudioObjectID) -> AudioInputDevice? {
        // Only devices with input streams can record.
        var streams = address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &size) == noErr, size > 0 else { return nil }
        guard let uid = string(id, kAudioDevicePropertyDeviceUID), !uid.isEmpty else { return nil }
        // AVAudioEngine joins the default input and output into a private device of its own; not a microphone.
        guard !uid.hasPrefix("CADefaultDeviceAggregate") else { return nil }

        let transport: AudioInputDevice.Transport = switch number(id, kAudioDevicePropertyTransportType) {
        case kAudioDeviceTransportTypeBuiltIn: .builtIn
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: .bluetooth
        case kAudioDeviceTransportTypeUSB: .usb
        case kAudioDeviceTransportTypeContinuityCaptureWired, kAudioDeviceTransportTypeContinuityCaptureWireless: .continuity
        case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate: .virtual
        default: .other
        }
        return AudioInputDevice(
            id: id, uid: uid, name: string(id, kAudioObjectPropertyName) ?? uid, transport: transport)
    }

    private static func number(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr, let value else {
            return nil
        }
        return value.takeRetainedValue() as String
    }
}
