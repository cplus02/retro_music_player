// SPDX-License-Identifier: GPL-3.0-or-later
// MT-32 ROM preflight for the App layer (v1.8 A3).
//
// Uses the 88emu inventory through MT32ROMManager (App never imports MidiBackends),
// never writes the managed library, and never touches engine state.

import Foundation
import MidiBackends

enum MT32ROMInspector {
    static func inspect(urls: [URL]) -> MT32ROMInspection {
        var files: [URL] = []
        var seen = Set<String>()
        let manager = FileManager.default
        for url in urls {
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: url.path, isDirectory: &isDirectory)
            else { continue }
            if isDirectory.boolValue {
                let contents =
                    (try? manager.contentsOfDirectory(
                        at: url, includingPropertiesForKeys: [.isRegularFileKey]
                    )) ?? []
                for file in contents.sorted(by: { $0.path < $1.path }) {
                    guard
                        ((try? file.resourceValues(forKeys: [.isRegularFileKey]))?
                            .isRegularFile) == true,
                        seen.insert(file.path).inserted
                    else { continue }
                    files.append(file)
                }
            } else if seen.insert(url.path).inserted {
                files.append(url)
            }
        }
        let scan = MT32ROMManager.scan(files: files)
        var identified: [MT32IdentifiedROMFile] = []
        var unrecognized: [URL] = []
        for file in files.sorted(by: { $0.path < $1.path }) {
            let machines = MT32ROMManager.machineIDsMatching(file: file)
            if machines.isEmpty {
                unrecognized.append(file)
                continue
            }
            identified.append(
                MT32IdentifiedROMFile(
                    sourceURL: file,
                    sha1: MT32ROMManager.sha1Hex(file: file) ?? "",
                    matchedMachineIDs: machines
                ))
        }
        return MT32ROMInspection(
            complete: scan.complete.map { set in
                MT32ROMSetInfo(
                    machineID: set.machineID,
                    family: family(set.family),
                    controlDescription: set.controlDescription,
                    pcmDescription: set.pcmDescription,
                    controlSHA1: set.controlSHA1,
                    pcmSHA1: set.pcmSHA1
                )
            },
            incomplete: scan.incomplete.map { set in
                MT32IncompleteROMInfo(
                    machineID: set.machineID,
                    family: family(set.family),
                    hasControl: set.hasControl,
                    hasPCM: set.hasPCM,
                    hasReverb: set.hasReverb
                )
            },
            identifiedFiles: identified,
            unrecognized: unrecognized
        )
    }

    private static func family(_ family: MidiBackends.MT32ROMFamily) -> MT32ROMFamily {
        switch family {
        case .cm32l: return .cm32l
        case .mt32New: return .mt32New
        case .mt32Old: return .mt32Old
        case .unknown: return .unknown
        }
    }
}
