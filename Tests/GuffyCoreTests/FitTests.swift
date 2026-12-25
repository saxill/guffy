import XCTest
@testable import GuffyCore

final class FitTests: XCTestCase {
    /// Conversation memory and working space that llama.cpp b13171 itself reported (`llama-fit-params
    /// -fitp on -np 1`) for models of these shapes, in units of 1024 × 1024 bytes.
    private static let engineSays: [(name: String, shape: ModelShape, context: UInt64, conversation: UInt64, working: UInt64)] = {
        func shape(_ layers: UInt64, _ embedding: UInt64, _ heads: UInt64, _ size: UInt64, _ words: UInt64) -> ModelShape {
            ModelShape(layers: layers, embedding: embedding, vocabulary: words, fullBytes: layers * heads * size * 2 * 2)
        }
        let small = shape(24, 896, 2, 64, 151_936), four = shape(36, 2_560, 4, 128, 151_936)
        let eight = shape(32, 4_096, 8, 128, 128_256), seventy = shape(80, 8_192, 8, 128, 128_256)
        let experts = shape(48, 2_048, 4, 128, 151_936)
        var gemma = shape(10, 5_376, 16, 128, 262_208)
        gemma.windowBytes = 52 * 16 * 128 * 2 * 2
        gemma.window = 1_024
        return [
            ("Qwen 0.5B", small, 4_096, 48, 309), ("Qwen 0.5B", small, 32_768, 384, 337),
            ("Qwen3 4B", four, 4_096, 288, 325), ("Qwen3 4B", four, 32_768, 2_304, 358),
            ("Llama 8B", eight, 4_096, 512, 294), ("Llama 8B", eight, 32_768, 4_096, 330),
            ("Llama 70B", seventy, 4_096, 1_280, 334), ("Llama 70B", seventy, 32_768, 10_240, 378),
            ("Qwen3 30B A3B", experts, 4_096, 384, 320), ("Qwen3 30B A3B", experts, 32_768, 3_072, 348),
            ("Gemma 3 27B", gemma, 4_096, 944, 570), ("Gemma 3 27B", gemma, 32_768, 3_184, 608),
        ]
    }()

    func testMemoryMatchesLlamaCpp() {
        for row in Self.engineSays {
            XCTAssertEqual(row.shape.conversationBytes(context: row.context) >> 20, row.conversation, row.name)
            // Our figure has 200 more on top, for the program around the model.
            let working = Double(row.shape.workingBytes(context: row.context) >> 20) - 200
            XCTAssertEqual(working, Double(row.working), accuracy: 16, row.name)
        }
    }

    func testWindowedLayersAreReadFromTheFile() throws {
        var file = FileBuilder()
        file.set("general.architecture", "gemma3")
        for (key, value) in [("block_count", 62), ("context_length", 131_072), ("embedding_length", 5_376), ("attention.head_count", 32),
                             ("attention.head_count_kv", 16), ("attention.key_length", 128), ("attention.value_length", 128),
                             ("attention.sliding_window", 1_024)] as [(String, UInt32)] {
            file.set("gemma3.\(key)", value)
        }
        let folder = Folder()
        let shape = ModelShape(try GGUFFile(path: folder.write(file.data)))
        XCTAssertEqual(shape.conversationBytes(context: 32_768) >> 20, 3_184)
    }

    func testVerdicts() {
        let shape = Self.engineSays[4].shape
        func verdict(_ gigabytes: Double, _ mac: MacInfo) -> Fit.Verdict {
            let weights = UInt64(gigabytes * 1e9)
            return FitCheck.fit(shape: shape, weights: weights, load: ReadingLoad(bytes: weights, layers: 32), context: 8_192, on: mac).verdict
        }
        XCTAssertEqual(verdict(4.9, .m2Pro), .fits)
        XCTAssertEqual(verdict(19.5, .m2Pro), .tight)
        XCTAssertEqual(verdict(25, .m2Pro), .slow)
        XCTAssertEqual(verdict(40, .m2Pro), .tooBig)
        XCTAssertEqual(verdict(4.9, .oldIntel), .fits)
        XCTAssertEqual(verdict(25, .oldIntel), .tooBig)
    }

    func testBusyMac() {
        let fit = FitCheck.fit(shape: Self.engineSays[4].shape, weights: 9 << 30, load: ReadingLoad(bytes: 9 << 30, layers: 32),
                               context: 4_096, on: .oldIntel)
        XCTAssertEqual(fit.verdict, .fits)
        XCTAssertTrue(fit.busy)
    }

    func testLargestFileFits() {
        let shape = Self.engineSays[4].shape
        let size = FitCheck.largestFile(shape: shape, on: .m2Pro)!
        let fit = FitCheck.fit(shape: shape, weights: size, load: ReadingLoad(bytes: size, layers: 32), context: 4_096, on: .m2Pro)
        XCTAssertEqual(fit.verdict, .tight)
    }

    func testConversationLengths() {
        XCTAssertEqual(FitCheck.choices(trained: 40_960), [4_096, 8_192, 16_384, 32_768, 40_960])
        XCTAssertEqual(FitCheck.choices(trained: 512), [512])
        XCTAssertEqual(FitCheck.choices(trained: 4_096), [4_096])
        XCTAssertEqual(FitCheck.choices(trained: 0), [4_096, 8_192])
    }

    // MARK: - Speed, against published measurements

    /// github.com/ggml-org/llama.cpp/discussions/4167, tokens a second for a 7B model with 32 layers.
    /// The formula's two constants were tuned on these rows.
    private static let tuned: [(chip: String, bandwidth: Double, f16: Double?, q8: Double, q4: Double)] = [
        ("M1", 68, nil, 7.92, 14.19), ("M1", 68, nil, 7.91, 14.15), ("M1 Pro", 200, 12.75, 21.95, 35.52), ("M1 Pro", 200, 12.75, 22.34, 36.41),
        ("M1 Max", 400, 22.55, 37.81, 54.61), ("M1 Max", 400, 23.03, 40.2, 61.19), ("M1 Ultra", 800, 33.92, 55.69, 74.93), ("M1 Ultra", 800, 37.01, 59.87, 83.73),
        ("M2", 100, nil, 12.18, 21.7), ("M2", 100, 6.72, 12.21, 21.91), ("M2 Pro", 200, 12.47, 22.7, 37.87), ("M2 Pro", 200, 13.06, 23.01, 38.86),
        ("M2 Max", 400, 24.16, 39.97, 60.99), ("M2 Max", 400, 24.65, 41.83, 65.95), ("M2 Ultra", 800, 39.86, 62.14, 88.64), ("M2 Ultra", 800, 41.02, 66.64, 94.27),
        ("M3", 100, nil, 12.27, 21.34), ("M3 Pro", 150, nil, 17.44, 30.65), ("M3 Pro", 150, 9.89, 17.53, 30.74), ("M3 Max", 300, 19.54, 34.3, 56.58),
        ("M3 Max", 400, 25.09, 42.75, 66.31), ("M3 Ultra", 800, 42.24, 63.55, 88.4), ("M3 Ultra", 800, 39.78, 63.93, 92.14), ("M4", 120, 7.43, 13.54, 24.11),
        ("M4 Pro", 273, 17.19, 30.54, 49.64), ("M4 Pro", 273, 17.18, 30.69, 50.74), ("M4 Max", 410, 24.29, 43.87, 69.95), ("M4 Max", 546, 31.64, 54.05, 83.06),
        ("M5", 154, nil, 18.42, 31.88), ("M5 Pro", 307, 21.39, 38.94, 67.59), ("M5 Pro", 307, 21.55, 38.92, 66.33), ("M5 Max", 614, 37.11, 72.42, 119.92),
        ("M5 Ultra", 1_228, 73.6, 119.01, 179.1), ("M6", 154, 11.59, 21.01, 35.74),
    ]

    /// github.com/XiongjieDai/GPU-Benchmarks-on-LLM-Inference, Llama 3. Not used for tuning.
    private static let unseen: [(chip: String, bandwidth: Double, gigabytes: Double, layers: UInt64, measured: Double)] = [
        ("M1", 68, 4.58, 32, 9.72), ("M1 Max", 400, 4.58, 32, 34.49), ("M1 Max", 400, 14.96, 32, 18.43), ("M1 Max", 400, 39.59, 80, 4.09),
        ("M2 Ultra", 800, 4.58, 32, 76.28), ("M2 Ultra", 800, 14.96, 32, 36.25), ("M2 Ultra", 800, 39.59, 80, 12.13), ("M2 Ultra", 800, 131.42, 80, 4.71),
        ("M3 Max", 400, 4.58, 32, 50.74), ("M3 Max", 400, 14.96, 32, 22.39), ("M3 Max", 400, 39.59, 80, 7.53),
    ]

    private func ratios(_ rows: [(String, Double, Double, UInt64, Double)]) -> [Double] {
        rows.map { chip, bandwidth, gigabytes, layers, measured in
            let load = ReadingLoad(bytes: UInt64(gigabytes * Double(1 << 30)), layers: layers)
            return SpeedEstimate.typical(load, chip: "Apple \(chip)", bandwidth: bandwidth)! / measured
        }
    }

    private func summary(_ name: String, _ ratios: [Double]) -> (median: Double, inRange: Int) {
        let misses = ratios.map { abs($0 - 1) }.sorted()
        // The popup shows 0.65 to 1.1 times the typical speed.
        let inRange = ratios.filter { 1 / $0 >= 0.65 && 1 / $0 <= 1.1 }.count
        print(String(format: "%@: typical miss %.0f%%, worst %.0f%%, inside the range shown %d of %d", name,
                     misses[misses.count / 2] * 100, misses.last! * 100, inRange, ratios.count))
        return (misses[misses.count / 2], inRange)
    }

    func testSpeedEstimate() {
        var rows: [(String, Double, Double, UInt64, Double)] = []
        for row in Self.tuned {
            if let f16 = row.f16 { rows.append((row.chip, row.bandwidth, 12.46, 32, f16)) }
            rows.append((row.chip, row.bandwidth, 6.67, 32, row.q8))
            rows.append((row.chip, row.bandwidth, 3.56, 32, row.q4))
        }
        let tuned = summary("tuned on", ratios(rows))
        XCTAssertLessThan(tuned.median, 0.08)
        let unseen = summary("never seen", ratios(Self.unseen.map { ($0.chip, $0.bandwidth, $0.gigabytes, $0.layers, $0.measured) }))
        XCTAssertLessThan(unseen.median, 0.2)
        XCTAssertGreaterThanOrEqual(unseen.inRange, 9)
    }

    func testExpertsCountOnlyWhenUsed() {
        let shape = ModelShape(layers: 1, experts: 128, expertsUsed: 8)
        func tensor(_ name: String, _ bytes: UInt64) -> Tensor {
            Tensor(name: name, shape: [bytes], typeID: 24, offset: 0, elements: bytes, bytes: bytes)
        }
        let load = ReadingLoad(tensors: [tensor("token_embd.weight", 500), tensor("output.weight", 100), tensor("blk.0.ffn_up_exps.weight", 1_600)], shape: shape)
        XCTAssertEqual(load.bytes, 200)
    }
}
