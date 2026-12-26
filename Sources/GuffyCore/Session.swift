import Foundation

/// Everything behind one popup. The window only passes messages between the page and this class,
/// so the whole app apart from the window can be run and tested without a Mac.
///
/// The page sends `{"do": "look" | "load" | "say" | "stop" | "unload", …}`.
/// It gets back `{"event": "opened" | "unreadable" | "loading" | "ready" | "text" | "thinking" | "done" | "failed", …}`.
public final class Session: @unchecked Sendable {
    public let path: String
    private let send: @Sendable (String) -> Void
    private let queue = DispatchQueue(label: "guffy.session")
    private var model: Model?
    private var engine: Engine?
    /// Counts loads and unloads, so that news from an engine that has since been replaced is dropped.
    private(set) var generation = 0
    private var answer: ChatStream?
    private var loadStarted = Date()

    public init(path: String, send: @escaping @Sendable (String) -> Void) {
        self.path = path
        self.send = send
    }

    private struct Request: Decodable {
        var `do`: String
        var context: UInt64?
        var messages: [ChatMessage]?
    }

    public func receive(_ line: String) {
        guard let request = try? JSONDecoder().decode(Request.self, from: Data(line.utf8)) else { return }
        queue.async { [self] in
            switch request.do {
            case "look": look()
            case "load": load(context: request.context ?? 4_096)
            case "say": say(request.messages ?? [])
            case "stop": answer?.cancel()
            case "unload": unload()
            default: break
            }
        }
    }

    /// Waits until the engine has been told to stop.
    public func close() { queue.sync { unload() } }

    // MARK: - Steps

    private struct Event: Encodable {
        struct Choice: Encodable {
            var fit: Fit
            var headline: String, needs: String, weights: String, conversation: String, working: String
            var speed: String?
        }
        var event: String
        var report: ModelReport?
        var mac: MacInfo?
        var macMemory: String?, comfortable: String?, free: String?
        var choices: [Choice]?
        var suggested: Int?
        var largestFile: String?
        var canLoad: Bool?
        var text: String?
        var details: String?
        var engine: String?
        var seconds: Double?
        var tokens: Int?
        var perSecond: Double?
    }

    private func emit(_ event: Event) {
        let encoder = JSONEncoder()
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        guard let data = try? encoder.encode(event) else { return }
        send(String(decoding: data, as: UTF8.self))
    }

    private func look() {
        do {
            let model = try Model(path: path)
            self.model = model
            let mac = MacInfo.current()
            let fits = model.fits(on: mac)
            let choices = fits.map {
                Event.Choice(fit: $0, headline: Words.headline($0), needs: Words.size($0.total), weights: Words.size($0.weights),
                             conversation: Words.size($0.conversation), working: Words.size($0.working), speed: Words.speed($0))
            }
            let tooBig = fits.allSatisfy { $0.verdict == .tooBig }
            emit(Event(event: "opened", report: model.report, mac: mac, macMemory: Words.installed(mac.memory),
                       comfortable: Words.size(mac.comfortable), free: Words.size(mac.free), choices: choices,
                       suggested: FitCheck.suggested(fits),
                       largestFile: tooBig ? model.largestFile(on: mac).map(Words.size) : nil,
                       canLoad: model.report.noChat == nil && !tooBig && engine(for: model) != nil))
        } catch {
            emit(Event(event: "unreadable", text: String(describing: error)))
        }
    }

    /// The packed engine, unless the model is too new for it and there is another one here.
    private func engine(for model: Model) -> EngineLocation? {
        EngineLocation.pick(EngineLocation.all(), needsNewer: model.report.needsNewerEngine)
    }

    private func load(context: UInt64) {
        guard let model, model.report.noChat == nil, engine == nil else { return }
        guard let location = engine(for: model) else {
            emit(Event(event: "failed", text: "The engine is missing from this copy of Guffy. Download the app again, or run “brew install llama.cpp”."))
            return
        }
        // Only lengths that were offered, so the page can't ask for something absurd.
        let lengths = FitCheck.choices(trained: model.shape.trainedContext)
        let length = lengths.last { $0 <= context } ?? lengths[0]
        loadStarted = Date()
        generation += 1
        let loading = generation
        let engine = Engine(location: location, parts: model.parts, context: length) { [weak self] state in
            guard let self else { return }
            self.queue.async { self.engineChanged(state, generation: loading) }
        }
        self.engine = engine
        emit(Event(event: "loading", engine: location.name))
        engine.start()
    }

    func engineChanged(_ state: Engine.State, generation: Int) {
        guard generation == self.generation else { return }
        switch state {
        case .ready:
            emit(Event(event: "ready", engine: engine?.location.name, seconds: Date().timeIntervalSince(loadStarted)))
        case .failed(let reason):
            let log = engine?.recentLog ?? ""
            engine = nil
            answer = nil
            emit(Event(event: "failed", text: reason, details: String(log.suffix(6_000)).shownWithLines))
        case .starting, .stopped: break
        }
    }

    private func say(_ messages: [ChatMessage]) {
        guard let engine, let port = engine.port, answer == nil, !messages.isEmpty else { return }
        let stream = ChatStream { [weak self] piece in
            guard let self else { return }
            self.queue.async { self.answered(piece) }
        }
        answer = stream
        stream.start(port: port, key: engine.key, messages: messages)
    }

    private func answered(_ piece: ChatStream.Piece) {
        // Nothing more is shown once the model has been taken out of memory.
        guard answer != nil else { return }
        switch piece {
        case .text(let text): emit(Event(event: "text", text: text))
        case .thinking(let text): emit(Event(event: "thinking", text: text))
        case .done(let tokens, let perSecond):
            answer = nil
            emit(Event(event: "done", tokens: tokens, perSecond: perSecond))
        case .failed(let text):
            answer = nil
            emit(Event(event: "done", text: text))
        }
    }

    private func unload() {
        answer?.cancel()
        answer = nil
        engine?.stop()
        engine = nil
        generation += 1
    }
}
