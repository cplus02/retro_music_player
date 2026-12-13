import AVFAudio
// SPDX-License-Identifier: GPL-3.0-or-later
// E24: Audio Unit component discovery (kAudioUnitType_MusicDevice).
//
// Control-side only (enumerates via AVAudioUnitComponentManager). The
// backend resolves an AudioUnitSelection to a concrete component at
// configure() time; a selection matching nothing is a loud
// backendInitFailed, never a silent fallback (except `.default`, which is
// defined as Apple DLSMusicDevice).
import AudioToolbox
import Foundation

/// One enumerable MusicDevice component (plain Swift values; the
/// AudioComponentDescription is rebuilt on demand).
public struct AudioUnitComponentInfo: Sendable, Equatable {
    public var name: String
    public var manufacturerName: String
    public var type: UInt32
    public var subtype: UInt32
    public var manufacturer: UInt32

    public init(
        name: String, manufacturerName: String, type: UInt32, subtype: UInt32,
        manufacturer: UInt32
    ) {
        self.name = name
        self.manufacturerName = manufacturerName
        self.type = type
        self.subtype = subtype
        self.manufacturer = manufacturer
    }

    public var componentDescription: AudioComponentDescription {
        AudioComponentDescription(
            componentType: type, componentSubType: subtype,
            componentManufacturer: manufacturer, componentFlags: 0,
            componentFlagsMask: 0
        )
    }
}

/// Which Audio Unit to host (LoadOptions.auUnit / midi-cli --au).
public enum AudioUnitSelection: Sendable, Equatable {
    /// System Apple DLSMusicDevice (always present on macOS).
    case `default`
    /// First MusicDevice whose name contains this (case-insensitive).
    case nameContains(String)
    /// Exact (type, subtype, manufacturer) triple.
    case component(type: UInt32, subtype: UInt32, manufacturer: UInt32)
}

public enum AudioUnitEnumerator {
    /// All registered kAudioUnitType_MusicDevice components.
    public static func musicDevices() -> [AudioUnitComponentInfo] {
        let desc = AudioComponentDescription(
            componentType: kAudioUnitType_MusicDevice, componentSubType: 0,
            componentManufacturer: 0, componentFlags: 0, componentFlagsMask: 0
        )
        return AVAudioUnitComponentManager.shared().components(matching: desc)
            .map { component in
                let info = component.audioComponentDescription
                return AudioUnitComponentInfo(
                    name: component.name,
                    manufacturerName: component.manufacturerName,
                    type: info.componentType, subtype: info.componentSubType,
                    manufacturer: info.componentManufacturer
                )
            }
    }

    /// Apple DLSMusicDevice (the Phase 1 default instrument).
    public static func defaultDLSMusicDevice() -> AudioUnitComponentInfo? {
        musicDevices().first {
            $0.type == kAudioUnitType_MusicDevice
                && $0.subtype == kAudioUnitSubType_DLSSynth
                && $0.manufacturer == kAudioUnitManufacturer_Apple
        }
    }

    /// Resolves a selection against the enumerated components (nil = match
    /// nothing; the backend turns that into backendInitFailed).
    public static func resolve(
        _ selection: AudioUnitSelection
    ) -> AudioUnitComponentInfo? {
        switch selection {
        case .default:
            return defaultDLSMusicDevice()
        case .nameContains(let needle):
            return musicDevices().first {
                $0.name.localizedCaseInsensitiveContains(needle)
            }
        case .component(let type, let subtype, let manufacturer):
            return musicDevices().first {
                $0.type == type && $0.subtype == subtype
                    && $0.manufacturer == manufacturer
            }
        }
    }
}
