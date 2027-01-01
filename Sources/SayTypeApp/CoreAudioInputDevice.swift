@preconcurrency import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import SayTypeCore

enum CoreAudioInputDeviceError: LocalizedError {
    case noInputDevices
    case couldNotSelectDevice(AudioInputCandidate, OSStatus)

    var errorDescription: String? {
        switch self {
        case .noInputDevices:
            "No usable microphone input device was found."
        case let .couldNotSelectDevice(candidate, status):
            "Could not use \(candidate.name) for microphone input. CoreAudio status \(status)."
        }
    }
}

enum CoreAudioInputDevice {
    static func applyPreferredInput(to engine: AVAudioEngine) throws -> AudioInputCandidate {
        let preferredUID = AudioInputPreferences.selectedDeviceUID()
        if preferredUID == nil,
           let defaultID = defaultInputDeviceID(),
           let defaultCandidate = usableInputCandidate(for: defaultID, isDefault: true) {
            return defaultCandidate
        }

        let devices = inputDevices()
        let action = AudioInputSelector.selectionAction(from: devices, preferredUID: preferredUID)
        if let preferredUID {
            let selectedPreferred: Bool
            switch action {
            case .useSystemDefault(let selected), .overrideDevice(let selected, _):
                selectedPreferred = selected.uid == preferredUID
            case nil:
                selectedPreferred = false
            }
            if !selectedPreferred {
                AppLog.write("selected audio input unavailable; using system default input")
            }
        }
        guard let action else {
            throw CoreAudioInputDeviceError.noInputDevices
        }

        switch action {
        case .useSystemDefault(let selected):
            return selected
        case .overrideDevice(let selected, let fallbackDefault):
            do {
                try setInputDevice(AUAudioObjectID(selected.id), on: engine.inputNode)
                return selected
            } catch {
                let nsError = error as NSError
                let status: OSStatus = nsError.domain == NSOSStatusErrorDomain
                    ? OSStatus(nsError.code)
                    : kAudioHardwareUnspecifiedError
                if let fallbackDefault {
                    let format = engine.inputNode.outputFormat(forBus: 0)
                    if format.sampleRate > 0 && format.channelCount > 0 {
                        AppLog.write(
                            "audio input override failed for \(selected.name) status=\(status); falling back to default input \(fallbackDefault.name)"
                        )
                        return fallbackDefault
                    }
                }
                throw CoreAudioInputDeviceError.couldNotSelectDevice(selected, status)
            }
        }
    }

    private static func setInputDevice(_ deviceID: AUAudioObjectID, on inputNode: AVAudioInputNode) throws {
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) {
            try inputNode.withAUAudioUnit { audioUnit in
                try applyDeviceID(deviceID, to: audioUnit)
            }
        } else {
            try applyDeviceID(deviceID, to: inputNode.auAudioUnit)
        }
        #else
        try applyDeviceID(deviceID, to: inputNode.auAudioUnit)
        #endif
    }

    private static func applyDeviceID(_ deviceID: AUAudioObjectID, to audioUnit: AUAudioUnit) throws {
        guard audioUnit.deviceID != deviceID else { return }
        try audioUnit.setDeviceID(deviceID)
    }

    static func inputDevices() -> [AudioInputCandidate] {
        let defaultInputID = defaultInputDeviceID()
        return deviceIDs().compactMap { deviceID in
            usableInputCandidate(for: deviceID, isDefault: defaultInputID == deviceID)
        }
    }

    private static func usableInputCandidate(
        for deviceID: AudioDeviceID,
        isDefault: Bool
    ) -> AudioInputCandidate? {
        let channels = inputChannelCount(for: deviceID)
        guard channels > 0 else {
            return nil
        }

        let uid = stringProperty(kAudioDevicePropertyDeviceUID, for: deviceID)
        let name = stringProperty(kAudioObjectPropertyName, for: deviceID)
        guard !AudioInputSelector.isPrivateAggregate(uid: uid, name: name) else {
            return nil
        }

        return AudioInputCandidate(
            id: deviceID,
            uid: uid,
            name: name,
            manufacturer: stringProperty(kAudioObjectPropertyManufacturer, for: deviceID),
            inputChannelCount: channels,
            transport: inputTransport(for: deviceID),
            isDefault: isDefault
        )
    }

    private static func deviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        )
        guard sizeStatus == noErr, dataSize > 0 else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        let dataStatus = ids.withUnsafeMutableBufferPointer { buffer -> OSStatus in
            guard let baseAddress = buffer.baseAddress else {
                return kAudioHardwareUnspecifiedError
            }
            return AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                0,
                nil,
                &dataSize,
                baseAddress
            )
        }
        guard dataStatus == noErr else {
            return []
        }
        return ids
    }

    private static func defaultInputDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else {
            return nil
        }
        return deviceID
    }

    private static func stringProperty(
        _ selector: AudioObjectPropertySelector,
        for deviceID: AudioDeviceID
    ) -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: CFString?
        var dataSize = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, pointer)
        }
        guard status == noErr else {
            return ""
        }
        return value as String? ?? ""
    }

    private static func inputChannelCount(for deviceID: AudioDeviceID) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize)
        guard sizeStatus == noErr, dataSize > 0 else {
            return 0
        }

        let rawPointer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawPointer.deallocate() }

        let dataStatus = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, rawPointer)
        guard dataStatus == noErr else {
            return 0
        }

        let buffers = UnsafeMutableAudioBufferListPointer(rawPointer.assumingMemoryBound(to: AudioBufferList.self))
        return buffers.reduce(UInt32(0)) { partial, buffer in
            partial + buffer.mNumberChannels
        }
    }

    private static func inputTransport(for deviceID: AudioDeviceID) -> AudioInputTransport {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &transport)
        guard status == noErr else {
            return .unknown
        }

        switch transport {
        case kAudioDeviceTransportTypeBuiltIn:
            return .builtIn
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return .bluetooth
        case kAudioDeviceTransportTypeUSB:
            return .usb
        case kAudioDeviceTransportTypeVirtual:
            return .virtual
        case kAudioDeviceTransportTypeUnknown:
            return .unknown
        default:
            return .other
        }
    }
}
