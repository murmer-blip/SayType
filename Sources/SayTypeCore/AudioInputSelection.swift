import Foundation

public enum AudioInputTransport: String, Equatable, Sendable {
    case builtIn
    case bluetooth
    case usb
    case virtual
    case other
    case unknown
}

public enum AudioInputPreferences {
    /// UserDefaults key (String): CoreAudio device UID of the manually selected input.
    /// Absent or empty means follow the macOS default input.
    public static let selectedDeviceUIDKey = "selectedAudioInputDeviceUID"

    public static func selectedDeviceUID(in defaults: UserDefaults = .standard) -> String? {
        guard let uid = defaults.string(forKey: selectedDeviceUIDKey), !uid.isEmpty else { return nil }
        return uid
    }

    public static func setSelectedDeviceUID(_ uid: String?, in defaults: UserDefaults = .standard) {
        if let uid, !uid.isEmpty {
            defaults.set(uid, forKey: selectedDeviceUIDKey)
        } else {
            defaults.removeObject(forKey: selectedDeviceUIDKey)
        }
    }
}

public struct AudioInputCandidate: Equatable, Sendable {
    public let id: UInt32
    public let uid: String
    public let name: String
    public let manufacturer: String
    public let inputChannelCount: UInt32
    public let transport: AudioInputTransport
    public let isDefault: Bool

    public init(
        id: UInt32,
        uid: String = "",
        name: String,
        manufacturer: String = "",
        inputChannelCount: UInt32,
        transport: AudioInputTransport,
        isDefault: Bool = false
    ) {
        self.id = id
        self.uid = uid
        self.name = name
        self.manufacturer = manufacturer
        self.inputChannelCount = inputChannelCount
        self.transport = transport
        self.isDefault = isDefault
    }
}

public enum AudioInputDeviceAction: Equatable, Sendable {
    case useSystemDefault(AudioInputCandidate)
    case overrideDevice(AudioInputCandidate, fallbackDefault: AudioInputCandidate?)
}

public enum AudioInputSelector {
    public static func preferredInput(from candidates: [AudioInputCandidate]) -> AudioInputCandidate? {
        candidates
            .filter { $0.inputChannelCount > 0 }
            .min { lhs, rhs in
                let lhsScore = score(lhs)
                let rhsScore = score(rhs)
                if lhsScore != rhsScore {
                    return lhsScore < rhsScore
                }
                if lhs.isDefault != rhs.isDefault {
                    return lhs.isDefault
                }
                return lhs.id < rhs.id
            }
    }

    /// CoreAudio creates private `CADefaultDeviceAggregate-*` devices behind other apps' engines;
    /// they are transient and must never be selected or offered.
    public static func isPrivateAggregate(uid: String, name: String) -> Bool {
        uid.hasPrefix("CADefaultDeviceAggregate")
            || name.hasPrefix("CADefaultDeviceAggregate")
    }

    public static func isPrivateAggregate(_ candidate: AudioInputCandidate) -> Bool {
        isPrivateAggregate(uid: candidate.uid, name: candidate.name)
    }

    private static func usableInputs(from candidates: [AudioInputCandidate]) -> [AudioInputCandidate] {
        candidates.filter { $0.inputChannelCount > 0 && !isPrivateAggregate($0) }
    }

    /// Inputs offered in the Microphone menu: usable, persistable (non-empty UID) inputs,
    /// excluding CoreAudio's private aggregates.
    public static func selectableInputs(from candidates: [AudioInputCandidate]) -> [AudioInputCandidate] {
        usableInputs(from: candidates)
            .filter { !$0.uid.isEmpty }
            .sorted { lhs, rhs in
                let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
            }
    }

    /// Menu titles parallel to `inputs`; duplicate names get the manufacturer when that tells
    /// them apart, otherwise an ordinal suffix.
    public static func menuTitles(for inputs: [AudioInputCandidate]) -> [String] {
        let nameCounts = Dictionary(inputs.map { ($0.name, 1) }, uniquingKeysWith: +)
        var seen: [String: Int] = [:]
        return inputs.map { input in
            let name = input.name.isEmpty ? "Unnamed Microphone" : input.name
            guard nameCounts[input.name, default: 0] > 1 else { return name }
            let ordinal = seen[input.name, default: 0] + 1
            seen[input.name] = ordinal
            let sameManufacturer = inputs.filter {
                $0.name == input.name && $0.manufacturer == input.manufacturer
            }
            if !input.manufacturer.isEmpty, sameManufacturer.count == 1 {
                return "\(name) (\(input.manufacturer))"
            }
            return "\(name) (\(ordinal))"
        }
    }

    /// Follows the macOS default input unless a connected, usable input matches `preferredUID`.
    /// A disconnected preferred input falls back to the current default; the UID stays saved so the
    /// device is used again on the next dictation after it reconnects.
    public static func selectionAction(
        from candidates: [AudioInputCandidate], preferredUID: String? = nil
    ) -> AudioInputDeviceAction? {
        let usable = usableInputs(from: candidates)
        let systemDefault = usable.first(where: \.isDefault)

        if let preferredUID, !preferredUID.isEmpty,
           let preferred = usable.first(where: { $0.uid == preferredUID }) {
            return preferred.isDefault
                ? .useSystemDefault(preferred)
                : .overrideDevice(preferred, fallbackDefault: systemDefault)
        }
        if let systemDefault {
            return .useSystemDefault(systemDefault)
        }
        // No usable default (e.g. default is output-only): pick the best remaining input.
        guard let selected = preferredInput(from: usable) else { return nil }
        return .overrideDevice(selected, fallbackDefault: nil)
    }

    private static func score(_ candidate: AudioInputCandidate) -> Int {
        switch candidate.transport {
        case .builtIn:
            return candidate.name.lowercased().contains("mic") ? 0 : 1
        case .usb, .other, .unknown:
            return candidate.isDefault ? 2 : 3
        case .bluetooth:
            return candidate.isDefault ? 4 : 5
        case .virtual:
            return candidate.isDefault ? 6 : 7
        }
    }
}
