// SPDX-License-Identifier: GPL-3.0-or-later
// BYOR ROM discovery (zero copyright risk — we never ship, embed, or
// fabricate Roland ROMs; we only identify user-provided files by SHA-1 via
// libmt32emu itself and describe what was found).
//
// Strategy: for every machine libmt32emu knows, traverse the directory with
// mt32emu_add_machine_rom_file (the library's own documented flow — it
// merges partial halves and replaces judiciously), then read back which
// control/PCM pair materialized. Complete sets sort by the mandated
// priority CM-32L > MT-32 New > MT-32 Old. Everything here is control-side
// (files + SHA-1); the RT path never touches the manager.
import CMT32Emu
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

/// One complete, backend-loadable control+PCM set for a machine. The
/// backend re-traverses the directory for this machine ID (the library's
/// own flow), so no paths need tracking here — halves merge identically.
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

/// A machine with only half its ROMs present (for "ROMs incomplete" UI).
public struct MT32IncompleteSet: Sendable, Equatable {
    public var machineID: String
    public var family: MT32ROMFamily
    public var hasControl: Bool
    public var hasPCM: Bool

    public init(
        machineID: String, family: MT32ROMFamily, hasControl: Bool, hasPCM: Bool
    ) {
        self.machineID = machineID
        self.family = family
        self.hasControl = hasControl
        self.hasPCM = hasPCM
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

public enum MT32ROMManager {
    /// Machine IDs libmt32emu supports (e.g. mt32_1_04 … cm32l_1_02).
    public static func machineIDs() -> [String] {
        let count = Int(mt32emu_get_machine_ids(nil, 0))
        guard count > 0 else { return [] }
        var ids: [String] = []
        ids.reserveCapacity(count)
        var slots: [UnsafePointer<CChar>?] = Array(repeating: nil, count: count)
        slots.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            _ = mt32emu_get_machine_ids(base, count)
            for i in 0..<count {
                if let bytes = buf[i] {
                    ids.append(String(cString: bytes))
                }
            }
        }
        return ids
    }

    /// Family from a machine ID prefix (unknown IDs rank last, never crash).
    public static func family(forMachineID id: String) -> MT32ROMFamily {
        if id.hasPrefix("cm32l") || id.hasPrefix("cm32ln") { return .cm32l }
        if id.hasPrefix("mt32_2") { return .mt32New }
        if id.hasPrefix("mt32_1") || id.hasPrefix("mt32_bluer") { return .mt32Old }
        return .unknown
    }

    /// Scans one directory (non-recursive, sorted traversal) for loadable
    /// ROM sets. Deterministic: same files → same result, every time.
    public static func scan(directory: URL) -> MT32ROMScan {
        scan(files: regularFiles(in: directory))
    }

    /// Scans an explicit file list (the directory scan's shared core; also
    /// used by MT-32 ROM's multi-file/folder preflight without copying anything).
    public static func scan(files input: [URL]) -> MT32ROMScan {
        let files = input.filter {
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }.sorted { $0.path < $1.path }
        let machines = machineIDs()
        var complete: [MT32ROMSet] = []
        var incomplete: [MT32IncompleteSet] = []
        var identifiedAnywhere = Set<String>()
        for machine in machines {
            let context = mt32emu_create_context(nullReportHandler(), nil)
            guard let context else { continue }
            defer { mt32emu_free_context(context) }
            for file in files {
                file.path.withCString { cPath in
                    _ = machine.withCString { cMachine in
                        mt32emu_add_machine_rom_file(context, cMachine, cPath)
                    }
                }
            }
            let info = readROMInfo(context: context)
            let hasControl = info.controlDescription != nil
            let hasPCM = info.pcmDescription != nil
            if hasControl, hasPCM {
                complete.append(
                    MT32ROMSet(
                        machineID: machine, family: family(forMachineID: machine),
                        directory: files.first?.deletingLastPathComponent()
                            ?? URL(fileURLWithPath: "/"),
                        controlDescription: info.controlDescription ?? "",
                        pcmDescription: info.pcmDescription ?? "",
                        controlSHA1: info.controlSHA1 ?? "",
                        pcmSHA1: info.pcmSHA1 ?? ""
                    ))
            } else if hasControl || hasPCM {
                incomplete.append(
                    MT32IncompleteSet(
                        machineID: machine, family: family(forMachineID: machine),
                        hasControl: hasControl, hasPCM: hasPCM
                    ))
            }
            for file in files where identifies(file: file, machine: machine) {
                identifiedAnywhere.insert(file.path)
            }
        }
        let invalid = files.map(\.path).filter { !identifiedAnywhere.contains($0) }
        complete.sort { rankLess($0.family, $0.machineID, $1.family, $1.machineID) }
        incomplete.sort { rankLess($0.family, $0.machineID, $1.family, $1.machineID) }
        return MT32ROMScan(complete: complete, incomplete: incomplete, invalid: invalid)
    }

    /// Every machine ID that recognizes one file (empty = unrecognized).
    public static func machineIDsMatching(file: URL) -> [String] {
        machineIDs().filter { identifies(file: file, machine: $0) }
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
        scan(directory: directory).complete.first
    }

    /// Loads one machine's ROMs into a context by re-traversing the set's
    /// directory (identical deterministic order as the scan, so partial
    /// halves merge exactly as they did during discovery).
    @discardableResult
    public static func load(
        set: MT32ROMSet, into context: MT32EmulatorContext
    ) -> Bool {
        for file in regularFiles(in: set.directory) {
            file.path.withCString { cPath in
                _ = set.machineID.withCString { cMachine in
                    mt32emu_add_machine_rom_file(context, cMachine, cPath)
                }
            }
        }
        let info = readROMInfo(context: context)
        return info.controlDescription != nil && info.pcmDescription != nil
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

    private static func regularFiles(in directory: URL) -> [URL] {
        guard
            let urls = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isRegularFileKey]
            )
        else { return [] }
        return
            urls.filter {
                (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile)
                    == true
            }
            .sorted { $0.path < $1.path }
    }

    /// Whether one file identifies as any ROM for one machine.
    static func identifies(file: URL, machine: String) -> Bool {
        var matched = false
        withUnsafeTemporaryAllocation(of: mt32emu_rom_info.self, capacity: 1) { info in
            let rc: Int32 = file.path.withCString { cPath in
                machine.withCString { cMachine in
                    mt32emu_identify_rom_file(info.baseAddress!, cPath, cMachine).rawValue
                }
            }
            matched = rc == 0
        }
        return matched
    }

    /// Reads the accumulated control/PCM info off a scratch context.
    private static func readROMInfo(context: MT32EmulatorContext) -> (
        controlDescription: String?, pcmDescription: String?,
        controlSHA1: String?, pcmSHA1: String?
    ) {
        withUnsafeTemporaryAllocation(of: mt32emu_rom_info.self, capacity: 1) { info in
            mt32emu_get_rom_info(context, info.baseAddress!)
            let rom = info.baseAddress!.pointee
            return (
                cStringOrNil(rom.control_rom_description),
                cStringOrNil(rom.pcm_rom_description),
                cStringOrNil(rom.control_rom_sha1_digest),
                cStringOrNil(rom.pcm_rom_sha1_digest)
            )
        }
    }

    /// The rom_info string fields lack nullability annotations (they import
    /// as IUOs) but ARE null when absent — funnel through Optional (safe)
    /// instead of unwrapping (traps).
    private static func cStringOrNil(_ ptr: UnsafePointer<CChar>?) -> String? {
        guard let ptr else { return nil }
        return String(cString: ptr)
    }

    static func nullReportHandler() -> mt32emu_report_handler_i {
        withUnsafeTemporaryAllocation(of: mt32emu_report_handler_i.self, capacity: 1) {
            buf in
            memset(buf.baseAddress!, 0, MemoryLayout<mt32emu_report_handler_i>.size)
            return buf.baseAddress!.pointee
        }
    }
}

/// Opaque libmt32emu context (alias documents intent at use sites).
public typealias MT32EmulatorContext = mt32emu_context
