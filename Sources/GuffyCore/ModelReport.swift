import Foundation

/// Everything the popup shows about a file, in plain words. Text from the file is made safe to show here.
public struct ModelReport: Codable, Sendable {
    public struct Fact: Codable, Sendable { public var label: String, value: String }
    public struct TypeShare: Codable, Sendable { public var type: String, tensors: Int, bytes: UInt64 }
    public struct FieldRow: Codable, Sendable { public var key: String, type: String, value: String }
    public struct TensorRow: Codable, Sendable { public var name: String, type: String, shape: String, bytes: UInt64? }
    public struct Template: Codable, Sendable { public var name: String, text: String, cut: Bool }

    public var file: String
    public var folder: String
    /// Size of the whole model on disk, all parts together.
    public var bytes: UInt64
    public var title: String
    public var quantization: String?
    public var parameters: UInt64
    public var architecture: String
    public var trainedContext: UInt64
    public var facts: [Fact]
    public var types: [TypeShare]
    public var templates: [Template]
    public var fields: [FieldRow]
    public var tensors: [TensorRow]
    public var tensorCount: Int
    /// Things that are wrong with the file, most serious first.
    public var problems: [String]
    /// Worth knowing, but nothing is broken.
    public var notes: [String]
    /// Why this file can't be loaded for a chat. Nil when it can.
    public var noChat: String?
    /// The packed engine doesn't know this kind of model, but a newer one might.
    public var needsNewerEngine: Bool

    static let mostTensorRows = 5_000
}

/// A file that was read, with what the popup and the engine need to know about it.
public struct Model: Sendable {
    public let path: String
    public let report: ModelReport
    let shape: ModelShape
    let load: ReadingLoad
    let weights: UInt64
    /// Every file the model is made of, the opened one included.
    let parts: [String]

    /// The memory check for each conversation length worth offering.
    public func fits(on mac: MacInfo) -> [Fit] {
        FitCheck.choices(trained: shape.trainedContext).map {
            FitCheck.fit(shape: shape, weights: weights, load: load, context: $0, on: mac)
        }
    }

    public func largestFile(on mac: MacInfo) -> UInt64? { FitCheck.largestFile(shape: shape, on: mac) }

    public init(path: String) throws {
        // Links aren't followed here: Hugging Face's cache keeps the real names only on its links,
        // and llama.cpp finds the parts of a split model by name.
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let opened = try GGUFFile(path: url.path)
        let split = SplitFiles(url: url, file: opened)

        // A split model keeps its description in the first part and spreads the tensors over all of them.
        var problems: [String] = []
        var main = opened
        var tensors = opened.tensors
        var bytes = opened.fileSize
        if let split {
            for (number, part) in split.found where part != url.path {
                do {
                    let file = try GGUFFile(path: part)
                    if number == 1 { main = file }
                    tensors += file.tensors
                    bytes += file.fileSize
                    if !file.isComplete { problems.append(Self.cutShort(file)) }
                } catch let problem as FileProblem {
                    problems.append("Part \(number) of \(split.count): \(problem.message)")
                }
            }
            if !split.missing.isEmpty {
                let list = split.missing.prefix(6).map(String.init).joined(separator: ", ")
                let more = split.missing.count > 6 ? " and \(split.missing.count - 6) more" : ""
                problems.insert("This model comes in \(split.count) files. Missing from this folder: part \(list)\(more).", at: 0)
            }
        }
        if !opened.isComplete { problems.insert(Self.cutShort(opened), at: 0) }

        self.path = split?.found.first?.path ?? url.path
        parts = split?.found.map(\.path) ?? [url.path]
        shape = ModelShape(main)
        load = ReadingLoad(tensors: tensors, shape: shape)
        weights = tensors.reduce(0) { min($0 + min($1.bytes ?? 0, 1 << 60), 1 << 60) }
        report = Self.describe(url: url, file: main, tensors: tensors, bytes: bytes, shape: shape,
                               problems: problems, parts: split?.count ?? 1)
    }

    private static func cutShort(_ file: GGUFFile) -> String {
        "The file is incomplete: \(Words.size(file.fileSize)) of \(Words.size(file.expectedSize)) is here. Download it again or let the download finish."
    }

    // MARK: - Words

    private static func describe(url: URL, file: GGUFFile, tensors: [Tensor], bytes: UInt64, shape: ModelShape,
                                 problems: [String], parts: Int) -> ModelReport {
        func text(_ key: String) -> String? {
            guard let value = file[key]?.string?.shown.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
            return String(value.prefix(300))
        }
        let arch = (text("general.architecture") ?? "unknown")
        func number(_ key: String) -> UInt64? { file["\(arch).\(key)"]?.whole }

        let parameters = tensors.reduce(UInt64(0)) { min($0 + min($1.elements, 1 << 60), 1 << 60) }

        var byType: [String: (Int, UInt64)] = [:]
        for tensor in tensors {
            let old = byType[tensor.typeName] ?? (0, 0)
            byType[tensor.typeName] = (old.0 + 1, min(old.1 + min(tensor.bytes ?? 0, 1 << 60), 1 << 60))
        }
        let types = byType.map { ModelReport.TypeShare(type: $0.key, tensors: $0.value.0, bytes: $0.value.1) }
            .sorted { ($0.bytes, $1.type) > ($1.bytes, $0.type) }
        let quantization = file["general.file_type"]?.whole.flatMap { fileTypeName($0 & ~1_024) } ?? types.first?.type

        var facts: [ModelReport.Fact] = []
        func add(_ label: String, _ value: String?) {
            if let value, !value.isEmpty { facts.append(.init(label: label, value: value)) }
        }
        add("Kind", arch)
        add("Parameters", parameters > 0 ? Words.count(parameters) : nil)
        add("Quantization", quantization)
        add("Trained context", shape.trainedContext > 0 ? "\(Words.grouped(shape.trainedContext)) tokens" : nil)
        add("Layers", shape.layers > 0 ? Words.grouped(shape.layers) : nil)
        if shape.experts > 0 { add("Experts", "\(shape.experts), \(shape.expertsUsed) at a time") }
        add("Vocabulary", shape.vocabulary > 0 ? "\(Words.grouped(shape.vocabulary)) tokens" : nil)
        add("Made by", text("general.author") ?? text("general.organization"))
        add("Converted by", text("general.quantized_by"))
        add("License", text("general.license.name") ?? text("general.license"))
        add("Source", text("general.source.url") ?? text("general.source.repo_url") ?? text("general.url") ?? text("general.repo_url"))
        add("Files", parts > 1 ? "\(parts) parts" : nil)
        add("GGUF version", String(file.version))

        var templates: [ModelReport.Template] = []
        for field in file.fields where field.key == "tokenizer.chat_template" || field.key.hasPrefix("tokenizer.chat_template.") {
            guard case .text(let body, let length) = field.value else { continue }
            let name = field.key == "tokenizer.chat_template" ? "default" : String(field.key.dropFirst(24)).shown
            templates.append(.init(name: name, text: body.shownWithLines, cut: length > UInt64(GGUFFile.Limits.keptText)))
        }

        let rows = file.fields.map {
            ModelReport.FieldRow(key: $0.key.shown, type: $0.value.typeName, value: preview($0.value))
        }
        let tensorRows = tensors.prefix(ModelReport.mostTensorRows).map {
            ModelReport.TensorRow(name: $0.name.shown, type: $0.typeName,
                                  shape: $0.shape.map { String($0) }.joined(separator: " × "), bytes: $0.bytes)
        }

        let kind = ChatKind(file: file, arch: arch, tensors: tensors)
        var noChat = kind.reason
        if !problems.isEmpty { noChat = noChat ?? "The file has to be complete before it can load." }

        var notes: [String] = []
        if noChat == nil, kind.needsNewerEngine {
            notes.append("The packed llama.cpp doesn't know this kind of model (“\(arch)”). If you have a newer one from Homebrew, Guffy uses that.")
        }
        if noChat == nil, !kind.needsNewerEngine, templates.isEmpty {
            notes.append("There's no chat template inside, so this may be a base model. It might continue your text instead of answering.")
        }
        if tensors.contains(where: { $0.bytes == nil }) {
            notes.append("Some tensors use a number format this version doesn't know, so the memory check is too low.")
        }

        return ModelReport(
            file: url.lastPathComponent.shown, folder: url.deletingLastPathComponent().path.shown, bytes: bytes,
            title: text("general.name") ?? url.deletingPathExtension().lastPathComponent.shown,
            quantization: quantization, parameters: parameters, architecture: arch, trainedContext: shape.trainedContext,
            facts: facts, types: types, templates: templates, fields: rows, tensors: Array(tensorRows),
            tensorCount: tensors.count, problems: problems, notes: notes, noChat: noChat,
            needsNewerEngine: kind.needsNewerEngine)
    }

    private static func preview(_ value: Value) -> String {
        switch value {
        case .unsigned(let n): return String(n)
        case .signed(let n): return String(n)
        case .number(let n): return String(n)
        case .flag(let on): return on ? "yes" : "no"
        case .text(let s, let length):
            let short = String(s.prefix(400)).shown
            return s.count > 400 ? "\(short)… (\(Words.grouped(length)) characters)" : short
        case .list(_, let count, let first):
            let start = first.prefix(8).map(preview).joined(separator: ", ")
            return count > 8 ? "\(start), … (\(Words.grouped(count)) in all)" : start
        }
    }
}

/// Whether this is something you can chat with at all.
private struct ChatKind {
    var reason: String?
    var needsNewerEngine = false

    init(file: GGUFFile, arch: String, tensors: [Tensor]) {
        let type = file["general.type"]?.string
        if arch == "clip" || type == "mmproj" {
            reason = "This is the part of a model that sees pictures. It works beside the main model file and can't chat by itself."
        } else if type == "adapter" {
            reason = "This is a LoRA adapter, a small change to another model. It can't run without that model."
        } else if type == "imatrix" {
            reason = "This is a table used while shrinking models, not a model."
        } else if tensors.isEmpty {
            reason = "There are no tensors inside, only a description. There is nothing to run."
        } else if Self.embedders.contains(arch) || (1...3).contains(file["\(arch).pooling_type"]?.whole ?? 0) {
            reason = "This model turns text into numbers for search. It doesn't write answers."
        } else if file["\(arch).pooling_type"]?.whole == 4 {
            reason = "This model scores search results. It doesn't write answers."
        } else if Self.voices.contains(arch) {
            reason = "This model makes sound, not text."
        } else if Self.pictures.contains(arch) {
            reason = "This model makes pictures. llama.cpp can't run it, but tools like ComfyUI can."
        } else if !KnownModels.architectures.contains(arch) {
            needsNewerEngine = true
        }
    }

    private static let embedders: Set<String> = [
        "bert", "modern-bert", "nomic-bert", "nomic-bert-moe", "neo-bert", "jina-bert-v2", "jina-bert-v3",
        "eurobert", "gemma-embedding", "gemma-embedding2", "llama-embed", "t5encoder",
    ]
    private static let voices: Set<String> = ["wavtokenizer-dec", "qwen3tts", "pockettts", "moshi", "zonos3", "kokoro", "tiny-voca"]
    private static let pictures: Set<String> = [
        "flux", "flux2", "sd1", "sd2", "sdxl", "sd3", "wan", "hunyuanvideo", "hunyuan-video", "ltxv", "auraflow",
        "qwen_image", "z_image", "lumina2", "hidream", "cosmos", "pixart", "chroma",
    ]
}

/// Large models are cut into files named "name-00001-of-00003.gguf".
struct SplitFiles {
    let count: Int
    let found: [(number: Int, path: String)]
    let missing: [Int]

    init?(url: URL, file: GGUFFile) {
        let name = url.lastPathComponent
        guard let total = file["split.count"]?.whole, total > 1, total <= 999,
              name.lowercased().hasSuffix(".gguf") else { return nil }
        // "-00001-of-00003.gguf" is 20 characters.
        let tail = Array(name.suffix(20).dropLast(5))
        guard tail.count == 15, tail[0] == "-", String(tail[6..<10]) == "-of-", Int(String(tail[10...])) == Int(total),
              let own = Int(String(tail[1..<6])), own >= 1, own <= Int(total) else { return nil }
        let base = String(name.dropLast(20))
        let folder = url.deletingLastPathComponent()
        var found: [(Int, String)] = []
        var missing: [Int] = []
        for number in 1...Int(total) {
            let part = folder.appendingPathComponent(String(format: "%@-%05d-of-%05d.gguf", base, number, Int(total)))
            if number == own { found.append((number, url.path)) }
            else if FileManager.default.fileExists(atPath: part.path) { found.append((number, part.path)) }
            else { missing.append(number) }
        }
        count = Int(total)
        self.found = found.map { (number: $0.0, path: $0.1) }
        self.missing = missing
    }
}
