import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Where a llama.cpp server is on this computer.
public struct EngineLocation: Equatable, Sendable {
    public var server: String
    /// The folder with the server and its libraries.
    public var folder: String
    public var name: String

    init(server: String, name: String) {
        let real = URL(fileURLWithPath: server).resolvingSymlinksInPath()
        self.server = real.path
        folder = real.deletingLastPathComponent().path
        self.name = name
    }

    var packed: Bool { name.hasPrefix("packed") }

    /// The packed engine, unless the model is too new for it: then the first other one, which on
    /// Apple Silicon is the current Homebrew and not a left-over Intel one.
    static func pick(_ all: [EngineLocation], needsNewer: Bool) -> EngineLocation? {
        needsNewer ? all.first { !$0.packed } ?? all.first : all.first
    }

    /// The packed engine first, then a llama.cpp the person installed, which may be newer.
    public static func all(packedIn resources: String? = Bundle.main.resourcePath) -> [EngineLocation] {
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x64"
        #endif
        var list: [(String, String)] = []
        if let resources { list.append(("\(resources)/engine/\(arch)/llama-server", "packed llama.cpp \(KnownModels.engineBuild)")) }
        #if !os(macOS)
        if let test = ProcessInfo.processInfo.environment["GUFFY_ENGINE"] { list.append((test, "test engine")) }
        #endif
        list.append(("/opt/homebrew/bin/llama-server", "llama.cpp from Homebrew"))
        list.append(("/usr/local/bin/llama-server", "llama.cpp from Homebrew"))
        return list.filter { FileManager.default.isExecutableFile(atPath: $0.0) }.map { EngineLocation(server: $0.0, name: $0.1) }
    }
}

/// One running llama.cpp server with one model in it.
///
/// It listens on this computer only, on a free port, and wants a key that is new each time. On a
/// Mac it runs in a sandbox: no internet, no writing outside a temporary folder of its own, no
/// asking macOS services for anything but what the graphics chip needs, and nothing under /Users
/// or /Volumes can be read except the model.
final class Engine: @unchecked Sendable {
    enum State: Equatable { case starting, ready, failed(String), stopped }

    let key: String
    private(set) var port: Int?
    let location: EngineLocation
    private let process = Process()
    /// The one folder the engine may write in. It is deleted when the engine stops.
    private let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("guffy-engine-\(UUID().uuidString)")
    private let lifeline = Pipe()
    private let output = Pipe()
    private let lock = NSLock()
    private let parts: [String]
    private var log = ""
    private var state = State.starting
    private let onChange: @Sendable (State) -> Void

    init(location: EngineLocation, parts: [String], context: UInt64, onChange: @escaping @Sendable (State) -> Void) {
        self.location = location
        self.parts = parts
        self.onChange = onChange
        key = (0..<4).map { _ in String(UInt64.random(in: .min ... .max), radix: 36) }.joined()

        var command: [String] = []
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        #if os(macOS)
        command = Sandbox.command(engine: location, parts: parts, scratch: scratch)
        #endif
        command += [location.server, "--model", parts[0], "--ctx-size", String(context), "--parallel", "1",
                    "--host", "127.0.0.1", "--port", "0", "--no-ui", "--offline", "--no-slots", "--cache-ram", "0"]

        // The shell in between watches a pipe from Guffy. If Guffy quits or crashes the pipe closes,
        // and the shell stops the server, so no model is ever left behind in memory.
        let watch = """
        exec 3<&0
        "$@" </dev/null 3<&- &
        server=$!
        # If Guffy crashed, nobody reads this shell's messages. They mustn't end it before it tidies up.
        trap '' PIPE
        (read -r _ <&3; kill -9 "$server") >/dev/null 2>&1 &
        watcher=$!
        exec 3<&-
        wait "$server"
        # Nothing of this shell's may outlive it: on Linux its end goes unnoticed while the watcher
        # still holds what the watcher inherited.
        kill "$watcher" 2>/dev/null
        wait "$watcher" 2>/dev/null
        rm -rf "$TMPDIR"
        """
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", watch, "guffy-engine"] + command
        // A short, known environment. The key goes here so that it doesn't show in the process list.
        process.environment = ["LLAMA_API_KEY": key, "PATH": "/usr/bin:/bin", "TMPDIR": scratch.path,
                               "HOME": NSHomeDirectory()]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = lifeline
        process.standardOutput = output
        process.standardError = output
    }

    func start() {
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            self?.read(String(decoding: data, as: UTF8.self))
        }
        process.terminationHandler = { [weak self] _ in
            guard let self else { return }
            // Let the last lines of the log arrive first, they say what went wrong.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { self.ended() }
        }
        // Background queues block signals, and a new process inherits that. Then it could never be
        // stopped politely, so signals are let through while it starts.
        var none = sigset_t(), before = sigset_t()
        sigemptyset(&none)
        pthread_sigmask(SIG_SETMASK, &none, &before)
        defer { pthread_sigmask(SIG_SETMASK, &before, nil) }
        do { try process.run() } catch {
            try? FileManager.default.removeItem(at: scratch)
            change(.failed("llama.cpp didn't start: \(error.localizedDescription)"))
        }
    }

    func stop() {
        change(.stopped)
        try? lifeline.fileHandleForWriting.close()
        try? FileManager.default.removeItem(at: scratch)
    }

    var recentLog: String { lock.lock(); defer { lock.unlock() }; return log }

    private func read(_ text: String) {
        lock.lock()
        log = String((log + text).suffix(40_000))
        let found = port == nil ? Self.port(in: log) : nil
        if let found { port = found }
        lock.unlock()
        if let found { waitUntilLoaded(port: found) }
    }

    /// The server says which free port it took. The wording has changed between versions.
    static func port(in log: String) -> Int? {
        for words in ["listening on http://127.0.0.1:", "hostname: 127.0.0.1, port: "] {
            guard let found = log.range(of: words) else { continue }
            let digits = log[found.upperBound...].prefix { $0.isNumber }
            // Wait for the rest of the line, or half a number could be read.
            guard digits.endIndex < log.endIndex, let port = Int(digits), port > 0, port < 65_536 else { continue }
            return port
        }
        return nil
    }

    /// Asks the server every quarter second whether the model is in memory yet.
    private func waitUntilLoaded(port: Int) {
        let setup = URLSessionConfiguration.ephemeral
        setup.connectionProxyDictionary = [:]
        let session = URLSession(configuration: setup)
        let address = URL(string: "http://127.0.0.1:\(port)/health")!
        @Sendable func ask() {
            lock.lock(); let waiting = state == .starting; lock.unlock()
            guard waiting else { return }
            session.dataTask(with: address) { [weak self] _, response, _ in
                guard let self else { return }
                if (response as? HTTPURLResponse)?.statusCode == 200 { self.change(.ready); return }
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) { ask() }
            }.resume()
        }
        ask()
    }

    private func ended() {
        try? lifeline.fileHandleForWriting.close()
        try? FileManager.default.removeItem(at: scratch)
        change(.failed(Self.reason(recentLog, parts: parts)))
    }

    private func change(_ new: State) {
        lock.lock()
        let old = state
        switch (old, new) {
        case (.stopped, _), (.failed, _): lock.unlock(); return
        default: state = new
        }
        lock.unlock()
        if old != new { onChange(new) }
    }

    /// llama.cpp's reasons, in plain words.
    static func reason(_ log: String, parts: [String] = []) -> String {
        let text = log.lowercased()
        if let range = log.range(of: "unknown model architecture: '") {
            let name = log[range.upperBound...].prefix { $0 != "'" }
            return "This llama.cpp doesn't know the model kind “\(String(name).shown)”. A newer one might: install it with “brew install llama.cpp” and open the file again."
        }
        if text.contains("failed to allocate") || text.contains("out of memory") || text.contains("insufficient memory") || text.contains("unable to allocate") {
            return "There wasn't enough free memory. Close some apps or pick a shorter conversation."
        }
        // The box turns down other things too, so only a line about the model's own file counts.
        let names = parts.map { URL(fileURLWithPath: $0).lastPathComponent.lowercased() }
        if text.split(separator: "\n").contains(where: { line in line.contains("operation not permitted") && names.contains { line.contains($0) } }) {
            return "macOS didn't let the engine read the file."
        }
        if text.contains("library not loaded") || text.contains("symbol not found") {
            return "The engine doesn't run on this version of macOS. It needs macOS 13.3 or later."
        }
        if text.contains("failed to load model") || text.contains("error loading model") {
            return "llama.cpp couldn't load this file."
        }
        return "llama.cpp stopped without saying why."
    }
}

#if os(macOS)
public enum Sandbox {
    /// Runs another program in the engine's box, to check what the box really stops.
    /// `scripts/check-mac.py` uses it.
    public static func attempt(tool: String, arguments: [String], model: String) -> Int32 {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("guffy-box-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let command = command(engine: EngineLocation(server: tool, name: "a test"), parts: [model], scratch: scratch)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst()) + [tool] + arguments
        do { try process.run() } catch { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    private static func realPath(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return path }
        defer { free(real) }
        return String(cString: real)
    }

    /// Paths go in as parameters, never into the rules' text, so a file name can't change the rules.
    static func command(engine: EngineLocation, parts: [String], scratch: URL) -> [String] {
        var rules = """
        (version 1)
        (allow default)
        (deny network*)
        (allow network-bind (local ip "localhost:*"))
        (allow network-inbound (local ip "localhost:*"))
        (deny file-write*)
        (allow file-write* (subpath (param "SCRATCH")) (literal "/dev/null") (literal "/dev/tty"))
        (deny mach-lookup)
        (allow mach-lookup (xpc-service-name "com.apple.MTLCompilerService") (global-name "com.apple.MTLCompilerService")
            (global-name "com.apple.bsd.dirhelper"))
        (deny file-read-data (subpath "/Users") (subpath "/Volumes"))
        (allow file-read-data (subpath (param "ENGINE")))
        (deny process-exec*)
        (allow process-exec* (literal (param "SERVER")))
        (deny process-fork)

        """
        let server = realPath(engine.server)
        var writable: [String] = []
        #if arch(arm64)
        var cache = [CChar](repeating: 0, count: 1_024)
        confstr(_CS_DARWIN_USER_CACHE_DIR, &cache, cache.count)
        let shaders = realPath(String(cString: cache)) + "/com.apple.metal"
        // Where macOS keeps compiled graphics programs, shared by programs that aren't apps. Without it
        // every load compiles them again. The Intel engine doesn't use the graphics chip.
        rules += "(allow file-write* (subpath (param \"SHADERS\")))\n"
        writable = ["-D", "SHADERS=\(shaders)"]
        #endif
        var command = ["/usr/bin/sandbox-exec"] + writable + ["-D", "ENGINE=\(realPath(engine.folder))", "-D", "SERVER=\(server)",
                       // Real places, as the box sees them: /var and /tmp are links into /private.
                       "-D", "SCRATCH=\(realPath(scratch.path))"]
        // The box looks at real places, so a link needs both its own path and what it points to.
        let real = parts.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        for (i, part) in Set(parts + real).sorted().enumerated() {
            rules += "(allow file-read-data (literal (param \"MODEL\(i)\")))\n"
            command += ["-D", "MODEL\(i)=\(part)"]
        }
        return command + ["-p", rules]
    }
}
#endif
