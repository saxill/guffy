import XCTest
@testable import GuffyCore

/// Files come from strangers. A bad one must end in a sentence, never in a crash, a hang or a huge allocation.
final class HostileFileTests: XCTestCase {
    private let folder = Folder()

    private func problem(_ data: Data, _ line: UInt = #line) -> String {
        do {
            _ = try GGUFFile(path: folder.write(data))
            XCTFail("was accepted", line: line)
            return ""
        } catch { return String(describing: error) }
    }

    private func problem(_ change: (inout FileBuilder) -> Void, _ line: UInt = #line) -> String {
        var file = FileBuilder.small
        change(&file)
        return problem(file.data, line)
    }

    func testImpossibleCounts() {
        XCTAssertTrue(problem { $0.fieldCount = .max }.contains("description fields"))
        XCTAssertTrue(problem { $0.tensorCount = .max }.contains("tensors"))
        XCTAssertTrue(problem { $0.tensorCount = 1 << 40 }.contains("tensors"))
    }

    func testTextLongerThanTheFile() {
        for length in [UInt64.max, UInt64.max - 7, 1 << 63, 1 << 40] {
            XCTAssertTrue(problem { $0.raw("a", type: 8, FileBuilder.bytes(length) + Data("hi".utf8)) }.contains("cut short"))
        }
    }

    func testListLongerThanTheFile() {
        for type in [UInt32(0), 4, 8, 12] {
            for count in [UInt64.max, UInt64.max / 8 + 1, 1 << 61, 1 << 33] {
                XCTAssertTrue(problem { $0.raw("a", type: 9, FileBuilder.bytes(type) + FileBuilder.bytes(count)) }.contains("claims a list"))
            }
        }
    }

    func testListInsideAList() {
        XCTAssertTrue(problem { $0.raw("a", type: 9, FileBuilder.bytes(UInt32(9)) + FileBuilder.bytes(UInt64(1))) }.contains("inside a list"))
    }

    func testUnknownValueKind() {
        XCTAssertTrue(problem { $0.raw("a", type: 77, Data(repeating: 0, count: 64)) }.contains("unknown kind of value (77)"))
    }

    func testRepeatedNames() {
        XCTAssertTrue(problem { $0.set("general.name", "Other") }.contains("twice"))
        XCTAssertTrue(problem { $0.tensor("output.weight", [1]) }.contains("twice"))
    }

    func testAlignment() {
        XCTAssertTrue(problem { $0.set("general.alignment", 0) }.contains("impossible data layout"))
        XCTAssertTrue(problem { $0.set("general.alignment", 48) }.contains("impossible data layout"))
        XCTAssertTrue(problem { $0.set("general.alignment", 1 << 31) }.contains("impossible data layout"))
        XCTAssertTrue(problem { $0.tensor("x", [32], offset: 7) }.contains("wrong place"))
    }

    func testTensorSizesThatOverflow() {
        XCTAssertTrue(problem { $0.tensor("x", [1 << 40, 1 << 40]) }.contains("impossible size"))
        XCTAssertTrue(problem { $0.tensor("x", [1 << 62]) }.contains("impossible size"))
        XCTAssertTrue(problem { $0.tensor("x", [8], offset: UInt64.max - 31) }.contains("outside the file"))
        XCTAssertTrue(problem { $0.tensor("x", [1, 1, 1, 1, 1]) }.contains("5 dimensions"))
        XCTAssertTrue(problem { $0.tensor("x", [31], type: 2) }.contains("number format"))
    }

    func testWrongFilesSayWhatTheyAre() {
        XCTAssertTrue(problem(Data()).contains("empty"))
        XCTAssertTrue(problem(Data("GGUF".utf8)).contains("first bytes"))
        XCTAssertTrue(problem(Data("<!DOCTYPE html><html><head>".utf8)).contains("web page"))
        XCTAssertTrue(problem(Data("version https://git-lfs.github.com/spec/v1\n".utf8)).contains("Git LFS"))
        XCTAssertTrue(problem(Data(repeating: 0, count: 4_096)).contains("zeros"))
        XCTAssertTrue(problem(Data([0x50, 0x4B, 3, 4]) + Data(repeating: 1, count: 100)).contains("zip"))
        XCTAssertTrue(problem(Data("hello, I am a text file".utf8)).contains("isn't a GGUF"))
        XCTAssertTrue(problem { $0.version = 1 }.contains("first version"))
        XCTAssertTrue(problem { $0.version = UInt32(3).byteSwapped }.contains("big-endian"))
        XCTAssertTrue(problem { $0.version = 9 }.contains("version 9"))
    }

    func testFoldersPipesAndMissingFiles() {
        XCTAssertThrowsError(try GGUFFile(path: folder.url.path)) { XCTAssertTrue("\($0)".contains("folder")) }
        XCTAssertThrowsError(try GGUFFile(path: "/nowhere/x.gguf")) { XCTAssertTrue("\($0)".contains("isn't there")) }
        let pipe = folder.url.appendingPathComponent("pipe.gguf").path
        XCTAssertEqual(mkfifo(pipe, 0o600), 0)
        XCTAssertThrowsError(try GGUFFile(path: pipe))
    }

    func testAbsurdModelNumbersDontOverflow() throws {
        var file = FileBuilder()
        file.set("general.architecture", "llama")
        for key in ["block_count", "context_length", "embedding_length", "attention.head_count", "attention.head_count_kv",
                    "attention.key_length", "attention.value_length", "attention.sliding_window", "expert_count",
                    "expert_used_count", "attention.sliding_window_pattern", "attention.shared_kv_layers"] {
            file.raw("llama.\(key)", type: 10, FileBuilder.bytes(UInt64.max))
        }
        file.tensor("a", [1 << 40, 1 << 20])
        file.tensor("b", [1 << 40, 1 << 20])
        let model = try Model(path: folder.write(file.data))
        for fit in model.fits(on: .m2Pro) { XCTAssertEqual(fit.verdict, .tooBig) }
        _ = model.largestFile(on: .m2Pro)
    }

    func testEveryPossibleCutIsNoticed() throws {
        let whole = FileBuilder.small.data
        for length in stride(from: 0, to: whole.count, by: whole.count > 6_000 ? 7 : 1) {
            let path = folder.write(whole.prefix(length))
            if let model = try? Model(path: path) {
                XCTAssertFalse(model.report.problems.isEmpty, "a cut at \(length) went unnoticed")
                XCTAssertNotNil(model.report.noChat)
            }
        }
        XCTAssertEqual(try Model(path: folder.write(whole)).report.problems, [])
    }

    /// Changes random bytes in a good file many times. Any overflow or wild index would stop the test run.
    func testRandomDamage() throws {
        let whole = [UInt8](FileBuilder.small.data)
        let header = whole.count - 15_360
        var random = Steady(state: 42)
        let interesting: [UInt8] = [0, 1, 0x7F, 0x80, 0xFF]
        let rounds = Int(ProcessInfo.processInfo.environment["GUFFY_FUZZ"] ?? "") ?? 15_000
        var accepted = 0
        for _ in 0..<rounds {
            var bytes = whole
            for _ in 0..<Int.random(in: 1...6, using: &random) {
                let at = Int.random(in: 4..<header, using: &random)
                if Bool.random(using: &random) {
                    bytes[at] = interesting.randomElement(using: &random)!
                } else {
                    for i in at..<min(at + 8, header) { bytes[i] = Bool.random(using: &random) ? 0xFF : UInt8.random(in: 0...255, using: &random) }
                }
            }
            if Int.random(in: 0..<4, using: &random) == 0 { bytes.removeLast(Int.random(in: 1..<bytes.count, using: &random)) }
            if let model = try? Model(path: folder.write(Data(bytes))) {
                accepted += 1
                for fit in model.fits(on: .m2Pro) { _ = Words.line(fit) }
                _ = model.largestFile(on: .m2Pro)
                _ = try JSONEncoder().encode(model.report.fields.map(\.key))
            }
        }
        print("random damage: \(rounds) files, \(accepted) still readable")
    }

    func testHiddenCharactersAreWrittenOut() {
        XCTAssertEqual("mit\u{202E}yrateirporp".shown, "mit‹202E›yrateirporp")
        XCTAssertEqual("a\u{0}b\nc".shown, "a‹0›b‹A›c")
        XCTAssertEqual("a\nb\u{200B}".shownWithLines, "a\nb‹200B›")
        XCTAssertEqual("naïve 模型 🦙".shown, "naïve 模型 🦙")
    }
}

/// The same random numbers in every run.
struct Steady: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

extension MacInfo {
    static let m2Pro = MacInfo(chip: "Apple M2 Pro", appleSilicon: true, memory: 32 << 30, free: 20 << 30,
                               graphics: 22_906_503_168, bandwidth: 200)
    static let oldIntel = MacInfo(chip: "Intel Core i7-9750H", appleSilicon: false, memory: 16 << 30, free: 9 << 30,
                                  graphics: nil, bandwidth: 28, bandwidthTimed: true)
}
