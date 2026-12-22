#!/usr/bin/env swift
// SPDX-License-Identifier: GPL-3.0-or-later
// Finder adds version labels when several builds advertise the same document types.
// Only unregister RMP copies; never delete files, reset Launch Services or quit apps.
import AppKit

let args = Array(CommandLine.arguments.dropFirst())
let apply = args == ["--apply"]
if !args.isEmpty && !apply {
    print("Usage: Scripts/cleanup-open-with.swift [--apply]  (default: preview only)")
    exit(args == ["--help"] ? 0 : 2)
}
let tool = URL(fileURLWithPath: "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister")
let installed = URL(fileURLWithPath: "/Applications/Retro Music Player.app", isDirectory: true).resolvingSymlinksInPath()
let mainID = "org.midiplayer.app"
let ids = [mainID, "org.midiplayer.app.experiment", "org.midiplayer.perfbase",
           "org.midiplayer.perfcurrent", "org.midiplayer.uibench.baseline"]

func matches(_ url: URL, _ id: String) -> Bool {
    guard let bundle = Bundle(url: url), bundle.bundleIdentifier == id,
          let exe = bundle.executableURL, exe.lastPathComponent == "MIDIPlayer" else { return false }
    return FileManager.default.isExecutableFile(atPath: exe.path)
}

guard matches(installed, mainID), FileManager.default.isExecutableFile(atPath: tool.path) else {
    print("Cannot verify installed Retro Music Player or lsregister. Nothing changed.")
    exit(1)
}
func duplicates() -> [URL] {
    var result = Set<URL>()
    for id in ids {
        for url in NSWorkspace.shared.urlsForApplications(withBundleIdentifier: id) {
            let copy = url.resolvingSymlinksInPath()
            guard copy.path != installed.path, matches(copy, id) else { continue }
            result.insert(copy)
        }
    }
    return result.sorted { $0.path < $1.path }
}
func register(_ flag: String, _ url: URL) throws -> Bool {
    let task = Process()
    task.executableURL = tool
    task.arguments = [flag, url.path]
    try task.run()
    task.waitUntilExit()
    return task.terminationStatus == 0
}
let copies = duplicates()
print("Keep: \(installed.path)")
for url in copies { print("Unregister: \(url.path)") }
print("\(copies.count) duplicate(s).")
if !apply { print("Preview only. Use --apply to unregister."); exit(0) }
if copies.isEmpty { exit(0) }
var failed = false
for url in copies {
    if try !register("-u", url) { failed = true; print("Failed: \(url.path)") }
}
if try !register("-f", installed) { failed = true; print("Could not refresh installed app.") }
let remaining = duplicates()
for url in remaining { print("Still registered: \(url.path)") }
print("Remaining duplicates: \(remaining.count)")
exit(failed || !remaining.isEmpty ? 1 : 0)
