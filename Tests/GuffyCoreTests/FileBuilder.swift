import Foundation
@testable import GuffyCore

/// Writes small .gguf files, right or wrong on purpose.
struct FileBuilder {
    var version: UInt32 = 3
    var fieldCount: UInt64?
    var tensorCount: UInt64?
    private var fields: [Data] = []
    private var tensors: [Data] = []
    var tensorData = Data()

    static func bytes<T: FixedWidthInteger>(_ n: T) -> Data { withUnsafeBytes(of: n.littleEndian) { Data($0) } }
    static func text(_ s: String) -> Data { bytes(UInt64(s.utf8.count)) + Data(s.utf8) }

    mutating func raw(_ key: String, type: UInt32, _ value: Data) { fields.append(Self.text(key) + Self.bytes(type) + value) }
    mutating func set(_ key: String, _ value: String) { raw(key, type: 8, Self.text(value)) }
    mutating func set(_ key: String, _ value: UInt32) { raw(key, type: 4, Self.bytes(value)) }
    mutating func words(_ key: String, _ list: [String]) {
        raw(key, type: 9, Self.bytes(UInt32(8)) + Self.bytes(UInt64(list.count)) + list.reduce(Data()) { $0 + Self.text($1) })
    }
    mutating func tensor(_ name: String, _ shape: [UInt64], type: UInt32 = 0, offset: UInt64 = 0) {
        tensors.append(Self.text(name) + Self.bytes(UInt32(shape.count)) + shape.reduce(Data()) { $0 + Self.bytes($1) }
            + Self.bytes(type) + Self.bytes(offset))
    }

    var data: Data {
        var out = Data("GGUF".utf8) + Self.bytes(version) + Self.bytes(tensorCount ?? UInt64(tensors.count))
            + Self.bytes(fieldCount ?? UInt64(fields.count))
        for field in fields { out += field }
        for tensor in tensors { out += tensor }
        if !tensorData.isEmpty {
            out += Data(repeating: 0, count: (32 - out.count % 32) % 32)
            out += tensorData
        }
        return out
    }

    /// A tiny complete model with everything a real one has.
    static var small: FileBuilder {
        var file = FileBuilder()
        file.set("general.architecture", "llama")
        file.set("general.name", "Tiny")
        file.set("general.license", "mit")
        file.set("general.file_type", 15)
        file.set("llama.block_count", 2)
        file.set("llama.context_length", 8_192)
        file.set("llama.embedding_length", 64)
        file.set("llama.attention.head_count", 4)
        file.set("llama.attention.head_count_kv", 2)
        file.words("tokenizer.ggml.tokens", (0..<40).map { "t\($0)" })
        file.set("tokenizer.chat_template", "{% for m in messages %}{{ m.content }}{% endfor %}")
        file.tensor("token_embd.weight", [64, 40], type: 1)
        file.tensor("output.weight", [64, 40], type: 0, offset: 5_120)
        file.tensorData = Data(repeating: 7, count: 5_120 + 10_240)
        return file
    }
}

/// A folder that is deleted after the test.
final class Folder {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("guffy-\(UUID().uuidString)")
    init() { try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }
    func write(_ data: Data, _ name: String = "model.gguf") -> String {
        let file = url.appendingPathComponent(name)
        try! data.write(to: file)
        return file.path
    }
}
