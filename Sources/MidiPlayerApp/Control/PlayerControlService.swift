// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

enum ControlError: Error {
    case invalid(String)
    case notFound(String)
    case failed(String)
    case confirmation(String)
    case busy(String)

    var detail: (code: String, message: String) {
        switch self {
        case .invalid(let text): ("invalid_arguments", text)
        case .notFound(let text): ("not_found", text)
        case .failed(let text): ("failed", text)
        case .confirmation(let text): ("confirmation_required", text)
        case .busy(let text): ("busy", text)
        }
    }
}

/// A single controller per app, sharing the window's model and coordinators.
@MainActor
public final class PlayerControlService {
    let vm: PlayerViewModel
    let actions: AppCommandActions
    let jobs = ControlJobs()
    var terminalLCD: (title: String, rows: [String])?

    public init(vm: PlayerViewModel, actions: AppCommandActions) {
        self.vm = vm
        self.actions = actions
    }

    func track(_ id: String) throws -> LibraryEntry {
        guard let uuid = UUID(uuidString: id),
            let entry = vm.library.entries.first(where: { $0.id == uuid })
        else {
            throw ControlError.notFound("Unknown track: \(id)")
        }
        return entry
    }

    private static var commands: [String] {
        ["help [command]", "capabilities", "watch", "telemetry", "quit"] + transportHelp + queueHelp
            + playlistHelp
            + libraryHelp + trackHelp + exportHelp + presentationHelp
    }

    func execute(_ args: [String]) async throws -> Any {
        guard let command = args.first else { throw ControlError.invalid("Missing command") }
        switch command {
        case "help":
            let prefix = args.dropFirst().joined(separator: " ")
            let lines = Self.commands.filter {
                prefix.isEmpty || $0 == prefix || $0.hasPrefix(prefix + " ")
            }
            guard !lines.isEmpty else { throw ControlError.invalid("Unknown command: \(prefix)") }
            return lines
        case "capabilities":
            guard args.count == 1 else { throw ControlError.invalid("Usage: rmp capabilities") }
            return [
                "protocolVersion": 1, "commands": Self.commands, "settings": true,
                "persistentSettings": [
                    "synth fm mode", "synth fm bank", "synth fluidsynth profx",
                    "synth fluidsynth gu-mapping", "soundstage eq-band", "soundstage stereo-width",
                    "soundstage reverb-mix", "soundstage crossfeed", "soundstage reset",
                ],
            ] as [String: Any]
        case "quit":
            guard args.count == 1 else { throw ControlError.invalid("Usage: rmp quit") }
            return ["quitting": true]
        case "telemetry":
            guard args.count == 1 else { throw ControlError.invalid("Usage: rmp telemetry") }
            return await telemetryDict()
        case "queue", "shuffle", "repeat", "skip-short": return try await queue(args)
        case "playlist": return try await playlist(args)
        case "library", "track": return try await library(args)
        case "export", "job": return try await export(args)
        case "view", "soundstage": return try await presentation(args)
        case "status", "play", "pause", "stop", "next", "previous", "seek", "volume", "mute",
            "tempo", "transpose", "loop", "synth", "channel":
            return try await transport(args)
        default: throw ControlError.invalid("Unknown command: \(command). See rmp --help.")
        }
    }

    public func reply(to request: Data) async -> (data: Data, quit: Bool) {
        do {
            guard let args = try? JSONDecoder().decode([String].self, from: request),
                !args.contains(where: { $0.utf8.contains(0) })
            else { throw ControlError.invalid("Expected a command argument array") }
            let result = try await execute(args)
            let envelope: [String: Any] = ["ok": true, "data": result]
            guard JSONSerialization.isValidJSONObject(envelope) else {
                throw ControlError.failed("Invalid command result")
            }
            return (try JSONSerialization.data(withJSONObject: envelope), args.first == "quit")
        } catch {
            let detail = ((error as? ControlError) ?? .failed(error.localizedDescription)).detail
            let envelope: [String: Any] = [
                "ok": false, "error": ["code": detail.code, "message": detail.message],
            ]
            let data =
                (try? JSONSerialization.data(withJSONObject: envelope))
                ?? Data(#"{"ok":false,"error":{"code":"failed","message":"Encoding failed"}}"#.utf8)
            return (data, false)
        }
    }
}
