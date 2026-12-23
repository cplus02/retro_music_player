// SPDX-License-Identifier: GPL-3.0-or-later
// BYOR: identify user-supplied images by content, never by filename.
// All scanning, assembly and staging happen off the audio thread.
import CryptoKit
import Foundation
import MidiEngineCore

/// ROM family driving the CM-32L > MT-32 New > MT-32 Old priority.
public enum MT32ROMFamily: String, Sendable, Equatable, CaseIterable {
    case cm32l
    case mt32New
    case mt32Old
    case unknown
}

/// A complete control, PCM and reverb set for one firmware version.
public struct MT32ROMSet: Sendable, Equatable {
    public var machineID: String
    public var family: MT32ROMFamily
    public var directory: URL
    public var controlDescription: String
    public var pcmDescription: String
    public var controlSHA1: String
    public var pcmSHA1: String

    public init(
        machineID: String, family: MT32ROMFamily, directory: URL,
        controlDescription: String, pcmDescription: String, controlSHA1: String,
        pcmSHA1: String
    ) {
        self.machineID = machineID
        self.family = family
        self.directory = directory
        self.controlDescription = controlDescription
        self.pcmDescription = pcmDescription
        self.controlSHA1 = controlSHA1
        self.pcmSHA1 = pcmSHA1
    }
}

/// A machine with some but not all of its required ROMs (for "ROMs incomplete" UI).
public struct MT32IncompleteSet: Sendable, Equatable {
    public var machineID: String
    public var family: MT32ROMFamily
    public var hasControl: Bool
    public var hasPCM: Bool
    public var hasReverb: Bool

    public init(
        machineID: String, family: MT32ROMFamily, hasControl: Bool, hasPCM: Bool,
        hasReverb: Bool = false
    ) {
        self.machineID = machineID
        self.family = family
        self.hasControl = hasControl
        self.hasPCM = hasPCM
        self.hasReverb = hasReverb
    }
}

/// Directory scan outcome: complete sets (priority-sorted), incomplete
/// machines, and files no machine identifies.
public struct MT32ROMScan: Sendable, Equatable {
    public var complete: [MT32ROMSet]
    public var incomplete: [MT32IncompleteSet]
    public var invalid: [String]

    public init(
        complete: [MT32ROMSet] = [], incomplete: [MT32IncompleteSet] = [],
        invalid: [String] = []
    ) {
        self.complete = complete
        self.incomplete = incomplete
        self.invalid = invalid
    }
}

extension MT32ROMScan {
    /// CM-32LN is experimental upstream. It can boot and accept DT1s but leave
    /// ordinary MIDI notes silent. Allow explicit selection, never choose it by default.
    package var automaticSet: MT32ROMSet? { complete.first { !$0.machineID.hasPrefix("cm32ln_") } }
}

public enum MT32ROMManager {
    public static func machineIDs() -> [String] { machines.map(\.id) }

    public static func family(forMachineID id: String) -> MT32ROMFamily {
        if id.hasPrefix("cm32l") { return .cm32l }
        if id.hasPrefix("mt32_2") { return .mt32New }
        if id.hasPrefix("mt32_1") || id.hasPrefix("mt32_bluer") { return .mt32Old }
        return .unknown
    }

    /// C API DeviceProfile keys, not the CLI aliases mt32old / mt32new.
    package static func deviceKey(for set: MT32ROMSet) -> String {
        switch family(forMachineID: set.machineID) {
        case .cm32l: return set.machineID.hasPrefix("cm32ln") ? "cm32ln" : "cm32l"
        case .mt32New: return "mt322x"
        case .mt32Old: return "mt321x"
        case .unknown: return ""
        }
    }

    public static func scan(directory: URL) -> MT32ROMScan {
        inventory(files: files(in: directory)).scan(directory: directory)
    }

    /// Multi-file/folder import preflight; the managed directory is rescanned after import.
    public static func scan(files input: [URL]) -> MT32ROMScan {
        let files = input.sorted { $0.path < $1.path }
        return inventory(files: files).scan(
            directory: files.first?.deletingLastPathComponent() ?? URL(fileURLWithPath: "/")
        )
    }

    /// Recheck the source at open time. Only the selected firmware is visible
    /// to 88emu, which otherwise picks a version from all images it recognizes.
    package static func withROMDirectory<T>(
        for set: MT32ROMSet, _ body: (URL) throws -> T
    ) throws -> T {
        try inventory(files: files(in: set.directory)).withROMDirectory(for: set, body)
    }

    public static func machineIDsMatching(file: URL) -> [String] {
        guard let (digest, _) = identify(file) else { return [] }
        return machines.filter { $0.matches(digest) }.map(\.id)
    }

    /// Lowercase 40-character SHA-1 of one file (streamed; no full read).
    public static func sha1Hex(file: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        var hasher = Insecure.SHA1()
        do {
            while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty {
                hasher.update(data: data)
            }
        } catch {
            return nil
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Best loadable set, if any (first of the priority-sorted complete list).
    public static func bestSet(in directory: URL) -> MT32ROMSet? {
        scan(directory: directory).automaticSet
    }

    private static func rankLess(
        _ leftFamily: MT32ROMFamily, _ leftID: String,
        _ rightFamily: MT32ROMFamily, _ rightID: String
    ) -> Bool {
        let left = (familyRank(leftFamily), leftID)
        let right = (familyRank(rightFamily), rightID)
        return left < right
    }

    private static func familyRank(_ family: MT32ROMFamily) -> Int {
        switch family {
        case .cm32l: return 0
        case .mt32New: return 1
        case .mt32Old: return 2
        case .unknown: return 3
        }
    }

    private static func files(in directory: URL) -> [URL] {
        let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]
        )
        return (files ?? []).sorted { $0.path < $1.path }
    }

    private static func inventory(files: [URL]) -> Inventory {
        var result = Inventory()
        for file in files {
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            else { continue }
            if let (digest, bytes) = identify(file),
                machines.contains(where: { $0.matches(digest) })
            {
                result.images[digest] = bytes
            } else {
                result.invalid.append(file.path)
            }
        }
        return result
    }

    /// 88emu catalogs the two 32 KiB DSP images by MD5. All other images,
    /// including control halves of that same size, use the existing SHA-1 IDs.
    private static func identify(_ file: URL) -> (String, Data)? {
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
            [0x8000, 0x10000, 0x20000, 0x40000, 0x80000, 0x100000].contains(size),
            let bytes = try? Data(contentsOf: file), bytes.count == size
        else { return nil }
        if size == 0x8000 {
            let md5 = Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            if md5 == oldReverb || md5 == newReverb { return (md5, bytes) }
        }
        let sha1 = Insecure.SHA1.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return (sha1, bytes)
    }

    /// A bounded snapshot: one copy per recognized digest, independent of file
    /// names, traversal order, and later modifications to the source files.
    struct Inventory {
        var images: [String: Data] = [:]
        var invalid: [String] = []

        func scan(directory: URL) -> MT32ROMScan {
            var result = MT32ROMScan(invalid: invalid)
            for machine in machines {
                let control = machine.control
                let pcm = machine.pcm
                let hasControl = control.isComplete(in: images)
                let hasPCM = pcm.isComplete(in: images)
                let hasReverb = images[machine.reverb] != nil
                if hasControl && hasPCM && hasReverb {
                    result.complete.append(
                        MT32ROMSet(
                            machineID: machine.id, family: machine.family, directory: directory,
                            controlDescription: control.name, pcmDescription: pcm.name,
                            controlSHA1: control.sha1, pcmSHA1: pcm.sha1
                        ))
                } else if hasControl || hasPCM || hasReverb {
                    result.incomplete.append(
                        MT32IncompleteSet(
                            machineID: machine.id, family: machine.family,
                            hasControl: hasControl, hasPCM: hasPCM, hasReverb: hasReverb
                        ))
                }
            }
            result.complete.sort { rankLess($0.family, $0.machineID, $1.family, $1.machineID) }
            result.incomplete.sort { rankLess($0.family, $0.machineID, $1.family, $1.machineID) }
            return result
        }

        func withROMDirectory<T>(for set: MT32ROMSet, _ body: (URL) throws -> T) throws -> T {
            guard let machine = machines.first(where: { $0.id == set.machineID }),
                machine.family == set.family, machine.control.sha1 == set.controlSHA1,
                machine.pcm.sha1 == set.pcmSHA1,
                let control = machine.control.data(in: images, interleave: true),
                let pcm = machine.pcm.data(in: images, interleave: false),
                let reverb = images[machine.reverb]
            else { throw EngineError.romUnavailable }

            let manager = FileManager.default
            let directory = manager.temporaryDirectory.appendingPathComponent(
                "rmp-mt32-\(UUID().uuidString)", isDirectory: true
            )
            try manager.createDirectory(
                at: directory, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            defer { try? manager.removeItem(at: directory) }
            try control.write(to: directory.appendingPathComponent("control.bin"))
            try pcm.write(to: directory.appendingPathComponent("wave.bin"))
            try reverb.write(to: directory.appendingPathComponent("reverb.bin"))
            return try body(directory)
        }
    }

    private struct Image {
        let name: String
        let sha1: String
        let halves: (String, String)?

        func matches(_ digest: String) -> Bool {
            sha1 == digest || halves?.0 == digest || halves?.1 == digest
        }

        func isComplete(in images: [String: Data]) -> Bool {
            if images[sha1] != nil { return true }
            guard let (a, b) = halves else { return false }
            return images[a] != nil && images[b] != nil
        }

        func data(in images: [String: Data], interleave: Bool) -> Data? {
            if let full = images[sha1] { return full }
            guard let (a, b) = halves, let first = images[a], let second = images[b],
                first.count == second.count
            else { return nil }
            if !interleave { return first + second }
            // Old control EPROMs: IC27 supplies even addresses, IC26 odd.
            var result = Data(capacity: first.count * 2)
            for (even, odd) in zip(first, second) {
                result.append(even)
                result.append(odd)
            }
            return result
        }
    }

    private struct Machine {
        let id: String
        let control: Image
        var family: MT32ROMFamily { MT32ROMManager.family(forMachineID: id) }
        var pcm: Image { family == .cm32l ? cmPCM : mtPCM }
        var reverb: String { family == .mt32Old ? oldReverb : newReverb }

        init(_ id: String, _ name: String, _ sha1: String, halves: (String, String)? = nil) {
            self.id = id
            self.control = Image(name: name, sha1: sha1, halves: halves)
        }

        func matches(_ digest: String) -> Bool {
            control.matches(digest) || pcm.matches(digest) || reverb == digest
        }
    }

    // 88emu 2.2.30 romRegistry.h: R15179857 (1.x only) and R15179917
    // (2.x and both CM boards) are not interchangeable.
    private static let oldReverb = "181499301ad745424fee81ad61102588"
    private static let newReverb = "46d3bb96193004181a4db38c0ba92b25"

    // Stable machine IDs, labels and SHA-1 fingerprints from the prior
    // ROMInfo.cpp catalog. The full MT-32 PCM is also the first CM chip.
    private static let mtPCM = Image(
        name: "MT-32 PCM ROM", sha1: "f6b1eebc4b2d200ec6d3d21d51325d5b48c60252",
        halves: (
            "3a1e19b0cd4036623fd1d1d11f5f25995585962b", "2cadb99d21a6a4a6f5b61b6218d16e9b43f61d01"
        )
    )
    private static let cmPCM = Image(
        name: "CM-32L/CM-64/LAPC-I PCM ROM", sha1: "289cc298ad532b702461bfc738009d9ebe8025ea",
        halves: (mtPCM.sha1, "3ad889fde5db5b6437cbc2eb6e305312fec3df93")
    )
    private static let machines: [Machine] = [
        Machine(
            "mt32_1_04", "MT-32 Control v1.04", "5a5cb5a77d7d55ee69657c2f870416daed52dea7",
            halves: (
                "9cd4858014c4e8a9dff96053f784bfaac1092a2e",
                "fe8db469b5bfeb37edb269fd47e3ce6d91014652"
            )
        ),
        Machine(
            "mt32_1_05", "MT-32 Control v1.05", "e17a3a6d265bf1fa150312061134293d2b58288c",
            halves: (
                "57a09d80d2f7ca5b9734edbe9645e6e700f83701",
                "52e3c6666db9ef962591a8ee99be0cde17f3a6b6"
            )
        ),
        Machine(
            "mt32_1_06", "MT-32 Control v1.06", "a553481f4e2794c10cfe597fef154eef0d8257de",
            halves: (
                "cc83bf23cee533097fb4c7e2c116e43b50ebacc8",
                "bf4f15666bc46679579498386704893b630c1171"
            )
        ),
        Machine(
            "mt32_1_07", "MT-32 Control v1.07", "b083518fffb7f66b03c23b7eb4f868e62dc5a987",
            halves: (
                "13f06b38f0d9e0fc050b6503ab777bb938603260",
                "c55e165487d71fa88bd8c5e9c083bc456c1a89aa"
            )
        ),
        Machine(
            "mt32_bluer", "MT-32 Control BlueRidge", "7b8c2a5ddb42fd0732e2f22b3340dcf5360edf92",
            halves: (
                "11a6ae5d8b6ee328b371af7f1e40b82125aa6b4d",
                "e0934320d7cbb5edfaa29e0d01ae835ef620085b"
            )
        ),
        Machine("mt32_2_03", "MT-32 Control v2.03", "5837064c9df4741a55f7c4d8787ac158dff2d3ce"),
        Machine("mt32_2_04", "MT-32 Control v2.04", "2c16432b6c73dd2a3947cba950a0f4c19d6180eb"),
        Machine("mt32_2_06", "MT-32 Control v2.06", "2869cf4c235d671668cfcb62415e2ce8323ad4ed"),
        Machine("mt32_2_07", "MT-32 Control v2.07", "47b52adefedaec475c925e54340e37673c11707c"),
        Machine(
            "cm32l_1_00", "CM-32L/LAPC-I Control v1.00", "73683d585cd6948cc19547942ca0e14a0319456d"),
        Machine(
            "cm32l_1_02", "CM-32L/LAPC-I Control v1.02", "a439fbb390da38cada95a7cbb1d6ca199cd66ef8"),
        Machine(
            "cm32ln_1_00", "CM-32LN/CM-500/LAPC-N Control v1.00",
            "dc1c5b1b90a4646d00f7daf3679733c7badc7077"),
    ]
}
