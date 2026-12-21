// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import RMPWire

private struct CommandFailure: LocalizedError {
    let code: String
    let message: String
    var errorDescription: String? { message }
}

@main
@MainActor
struct RMP {
    static func main() async {
        var args = Array(CommandLine.arguments.dropFirst())
        let json = args.contains("--json")
        let text = args.contains("--text") || args.first == "text"
        let tui = args.contains("--tui") || args.first == "tui"
        if args.first == "text" || args.first == "tui" { args.removeFirst() }
        args.removeAll { ["--json", "--text", "--tui"].contains($0) }
        let interactive =
            isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1
            && !["", "dumb"].contains(ProcessInfo.processInfo.environment["TERM"] ?? "")
        if [text, tui, json].filter({ $0 }).count > 1 {
            fail("invalid_arguments", "Choose one of --text, --tui or --json", json: json)
        }
        if tui || (args.isEmpty && interactive && !text && !json) {
            guard interactive && args.isEmpty else {
                fail(
                    "invalid_arguments", "rmp tui requires an interactive terminal and no command",
                    json: false)
            }
            do { try await Terminal.run() } catch {
                fail("unavailable", error.localizedDescription, json: false)
            }
            return
        }
        if args.isEmpty { args = ["help"] }
        if let last = args.last, last == "--help" || last == "-h" {
            args.removeLast()
            args.insert("help", at: 0)
        }
        let watch = args == ["watch"]
        if watch { args = ["status"] }
        if args.first == "quit", args.count != 1 {
            fail("invalid_arguments", "Usage: rmp quit", json: json)
        }
        resolvePaths(&args)
        do {
            let request = try JSONEncoder().encode(args)
            var launch = args.first != "quit"
            repeat {
                let (data, value) = try await response(request, launch: launch)
                launch = false
                if json {
                    write(data)
                } else if args.first == "help", let commands = value as? [String] {
                    print(
                        "Usage: rmp [--text | --json] COMMAND\n       rmp tui   (interactive terminal)\n"
                            + commands.map { "  " + $0 }.joined(separator: "\n"))
                } else {
                    if args.first == "quit" {
                        print("Quitting Retro Music Player")
                        return
                    }
                    write(Data(PlainText.render(value).utf8))
                }
                if watch { try await Task.sleep(for: .seconds(1)) }
            } while watch
        } catch RMPWireError.notRunning where watch {
            return
        } catch RMPWireError.notRunning where args.first == "quit" {
            if json {
                write(Data(#"{"ok":true,"data":{"quitting":false}}"#.utf8))
            } else {
                print("Retro Music Player is not running")
            }
        } catch let failure as CommandFailure {
            fail(failure.code, failure.message, json: json)
        } catch {
            fail("unavailable", error.localizedDescription, json: json)
        }
    }

    static func call(_ args: [String], launch: Bool = false) async throws -> Any {
        try await response(JSONEncoder().encode(args), launch: launch).1
    }

    private static func response(_ request: Data, launch: Bool) async throws -> (Data, Any) {
        let data = try await RMPWire.request(request, launchIfNeeded: launch)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let ok = object["ok"] as? Bool
        else { throw CocoaError(.fileReadCorruptFile) }
        if !ok {
            let error = object["error"] as? [String: String]
            throw CommandFailure(
                code: error?["code"] ?? "failed", message: error?["message"] ?? "Command failed")
        }
        guard let value = object["data"] else { throw CocoaError(.fileReadCorruptFile) }
        return (data, value)
    }

    // The GUI process does not share the calling shell's working directory.
    static func resolvePaths(_ args: inout [String]) {
        let importing =
            args.starts(with: ["library", "import"]) || args.starts(with: ["playlist", "import"])
        for i in args.indices where i > 0 && !args[i].hasPrefix("--") {
            let previous = args[i - 1]
            if (i == 1 && previous == "play")
                || (i >= 2 && importing && (i == 2 || args.first == "library"))
                || previous == "--output" || previous == "--path"
                || previous == "--background" || previous == "--file"
                || (i == 3 && args.starts(with: ["queue", "relink"]))
                || (i == 3 && args[i] != "reset" && args.starts(with: ["synth", "fm", "bank"]))
                || (i >= 2 && args.starts(with: ["queue", "add"])
                    && UUID(uuidString: args[i]) == nil)
            {
                args[i] = URL(fileURLWithPath: args[i]).path
            }
        }
    }

    static func write(_ data: Data) {
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([10]))
    }

    static func fail(_ code: String, _ message: String, json: Bool) -> Never {
        if json {
            let error: [String: Any] = ["ok": false, "error": ["code": code, "message": message]]
            if let data = try? JSONSerialization.data(withJSONObject: error) { write(data) }
        } else {
            FileHandle.standardError.write(Data("rmp: \(code): \(PlainText.safe(message))\n".utf8))
        }
        switch code {
        case "invalid_arguments": exit(2)
        case "not_found": exit(3)
        case "confirmation_required": exit(4)
        case "busy": exit(5)
        case "unavailable": exit(6)
        default: exit(1)
        }
    }
}
