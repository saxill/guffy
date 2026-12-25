import Foundation
import GuffyCore

/// `Guffy look model.gguf` and friends. Also how the tests on Linux drive the same code as the app.
enum Terminal {
    static let commands: [String: ([String]) -> Int32] = {
        var all: [String: ([String]) -> Int32] = [
            "look": look, "json": json, "session": session, "help": help, "--help": help, "-h": help,
        ]
        #if os(macOS)
        // Guffy box MODEL TOOL ARGUMENTS… runs a tool in the engine's sandbox.
        all["box"] = { $0.count < 2 ? help([]) : Sandbox.attempt(tool: $0[1], arguments: Array($0.dropFirst(2)), model: $0[0]) }
        #endif
        return all
    }()

    static func help(_: [String]) -> Int32 {
        print("""
        Guffy opens .gguf model files.

          Guffy look FILE     what the model is, and whether it fits this computer
          Guffy json FILE     everything in the file's description, as JSON
        """)
        return 0
    }

    private static func open(_ arguments: [String]) -> Model? {
        guard let path = arguments.first else { _ = help([]); return nil }
        do { return try Model(path: path) } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            return nil
        }
    }

    static func look(_ arguments: [String]) -> Int32 {
        guard let model = open(arguments) else { return 1 }
        let mac = MacInfo.current()
        print("\(model.report.title)\n")
        for fact in model.report.facts { print("  \(fact.label.padding(toLength: 17, withPad: " ", startingAt: 0))\(fact.value)") }
        print("\nOn this computer (\(mac.chip), \(Words.installed(mac.memory))):")
        for fit in model.fits(on: mac) { print("  " + Words.line(fit)) }
        for line in model.report.problems + model.report.notes + [model.report.noChat].compactMap({ $0 }) { print("\n\(line)") }
        return model.report.problems.isEmpty ? 0 : 1
    }

    static func json(_ arguments: [String]) -> Int32 {
        guard let model = open(arguments) else { return 1 }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(model.report) else { return 1 }
        print(String(decoding: data, as: UTF8.self))
        return 0
    }

    /// Speaks the same messages as the popup, one JSON object per line.
    static func session(_ arguments: [String]) -> Int32 {
        guard let path = arguments.first else { return help([]) }
        let lock = NSLock()
        let session = Session(path: path) { line in
            lock.lock(); defer { lock.unlock() }
            FileHandle.standardOutput.write(Data((line + "\n").utf8))
        }
        while let line = readLine() { session.receive(line) }
        session.close()
        return 0
    }
}
