import XCTest
@testable import GuffyCore

final class ModelTests: XCTestCase {
    private let folder = Folder()

    func testReport() throws {
        let report = try Model(path: folder.write(FileBuilder.small.data, "tiny.gguf")).report
        XCTAssertEqual(report.title, "Tiny")
        XCTAssertEqual(report.quantization, "Q4_K_M")
        XCTAssertEqual(report.parameters, 5_120)
        XCTAssertEqual(report.templates.first?.text, "{% for m in messages %}{{ m.content }}{% endfor %}")
        XCTAssertNil(report.noChat)
        XCTAssertTrue(report.facts.contains { $0.label == "License" && $0.value == "mit" })
        XCTAssertEqual(report.types.map(\.type), ["F32", "F16"])
    }

    private func reason(_ change: (inout FileBuilder) -> Void) throws -> String {
        var file = FileBuilder()
        change(&file)
        file.tensor("a.weight", [8])
        file.tensorData = Data(repeating: 0, count: 32)
        return try Model(path: folder.write(file.data)).report.noChat ?? "can chat"
    }

    func testFilesThatCantChatSayWhy() throws {
        XCTAssertTrue(try reason { $0.set("general.architecture", "clip") }.contains("sees pictures"))
        XCTAssertTrue(try reason { $0.set("general.architecture", "llama"); $0.set("general.type", "adapter") }.contains("LoRA"))
        XCTAssertTrue(try reason { $0.set("general.architecture", "bert") }.contains("search"))
        XCTAssertTrue(try reason { $0.set("general.architecture", "qwen3"); $0.set("qwen3.pooling_type", 3) }.contains("search"))
        XCTAssertTrue(try reason { $0.set("general.architecture", "flux") }.contains("pictures"))
        XCTAssertEqual(try reason { $0.set("general.architecture", "llama") }, "can chat")
        XCTAssertEqual(try reason { $0.set("general.architecture", "from-the-future") }, "can chat")
    }

    func testNewerModelsAreMarked() throws {
        var file = FileBuilder.small
        file = FileBuilder()
        file.set("general.architecture", "from-the-future")
        file.tensor("a", [8])
        file.tensorData = Data(repeating: 0, count: 32)
        XCTAssertTrue(try Model(path: folder.write(file.data)).report.needsNewerEngine)
    }

    func testSplitModels() throws {
        func part(_ number: Int, tensor: String) -> Data {
            var file = number == 1 ? FileBuilder.small : FileBuilder()
            file.raw("split.count", type: 2, FileBuilder.bytes(UInt16(3)))
            if number > 1 {
                file.tensor(tensor, [64])
                file.tensorData = Data(repeating: 1, count: 256)
            }
            return file.data
        }
        _ = folder.write(part(1, tensor: ""), "big-00001-of-00003.gguf")
        let second = folder.write(part(2, tensor: "blk.0.x"), "big-00002-of-00003.gguf")
        var model = try Model(path: second)
        XCTAssertTrue(model.report.problems[0].contains("Missing from this folder: part 3"), model.report.problems[0])
        XCTAssertNotNil(model.report.noChat)

        _ = folder.write(part(3, tensor: "blk.1.x"), "big-00003-of-00003.gguf")
        model = try Model(path: second)
        XCTAssertEqual(model.report.problems, [])
        XCTAssertEqual(model.report.title, "Tiny", "the description is in part 1")
        XCTAssertEqual(model.report.tensorCount, 4)
        XCTAssertTrue(model.path.hasSuffix("big-00001-of-00003.gguf"), "llama.cpp has to be given part 1")
        XCTAssertEqual(model.parts.count, 3)

        // Hugging Face's cache: the names are on links, the files have a checksum for a name.
        let cache = Folder(), names = Folder()
        for number in 1...3 {
            let name = "big-0000\(number)-of-00003.gguf"
            let blob = cache.write(try Data(contentsOf: folder.url.appendingPathComponent(name)), "blob\(number)")
            try FileManager.default.createSymbolicLink(atPath: names.url.appendingPathComponent(name).path, withDestinationPath: blob)
        }
        model = try Model(path: names.url.appendingPathComponent("big-00001-of-00003.gguf").path)
        XCTAssertEqual(model.report.problems, [])
        XCTAssertEqual(model.report.file, "big-00001-of-00003.gguf")
        XCTAssertEqual(model.parts.count, 3)
    }

    func testEngineMessages() {
        XCTAssertNil(Engine.port(in: "srv: listening on http://127.0.0.1:435"), "the line isn't finished yet")
        XCTAssertEqual(Engine.port(in: "srv: listening on http://127.0.0.1:43571\n"), 43_571)
        XCTAssertEqual(Engine.port(in: "main: HTTP server is listening, hostname: 127.0.0.1, port: 8081, http threads: 7\n"), 8_081)
        XCTAssertTrue(Engine.reason("error: unknown model architecture: 'newone'").contains("“newone”"))
        XCTAssertTrue(Engine.reason("ggml_metal: failed to allocate buffer").contains("memory"))
        let elsewhere = "cache: Operation not permitted\nerror loading model"
        XCTAssertEqual(Engine.reason(elsewhere, parts: ["/a/Model.gguf"]), "llama.cpp couldn't load this file.")
        XCTAssertTrue(Engine.reason("failed to open '/a/Model.gguf' (Operation not permitted)", parts: ["/a/Model.gguf"]).contains("macOS didn't let"))
    }

    func testPlainNumbers() {
        XCTAssertEqual(Words.size(4_920_000_000), "4.9 GB")
        XCTAssertEqual(Words.count(8_030_000_000), "8.0 billion")
        XCTAssertEqual(Words.grouped(131_072), "131,072")
        XCTAssertEqual(MacInfo.tidy("Intel(R) Core(TM) i7-9750H CPU @ 2.60GHz"), "Intel Core i7-9750H")
    }
}
