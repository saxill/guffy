import Foundation

/// How much memory a model needs for one length of conversation, and what that means on this computer.
public struct Fit: Codable, Sendable, Equatable {
    public enum Verdict: String, Codable, Sendable {
        case fits, tight, slow, tooBig
    }
    /// Length of the conversation in tokens.
    public var context: UInt64
    public var weights: UInt64
    public var conversation: UInt64
    public var working: UInt64
    public var verdict: Verdict
    /// It fits, but not until some open apps are closed.
    public var busy: Bool
    /// An estimated range of tokens a second. Never a measurement.
    public var slowest: Double?
    public var fastest: Double?

    public var total: UInt64 { weights + conversation + working }
}

/// The numbers a model needs for the sums, read from its description.
struct ModelShape: Equatable {
    var layers: UInt64 = 0
    var embedding: UInt64 = 0
    var vocabulary: UInt64 = 0
    var trainedContext: UInt64 = 0
    var experts: UInt64 = 0
    var expertsUsed: UInt64 = 0
    /// Bytes of conversation memory per token, for layers that remember everything.
    var fullBytes: UInt64 = 0
    /// The same for layers that only look back `window` tokens.
    var windowBytes: UInt64 = 0
    var window: UInt64 = 0
}

extension ModelShape {
    init(_ file: GGUFFile) {
        let arch = file["general.architecture"]?.string ?? ""
        func number(_ key: String) -> UInt64? { file["\(arch).\(key)"]?.whole }
        /// A value given once, or once per layer.
        func perLayer(_ key: String, _ layer: Int) -> UInt64? {
            guard let value = file["\(arch).\(key)"] else { return nil }
            if case .list(_, _, let first) = value { return layer < first.count ? first[layer].whole : nil }
            return value.whole
        }
        // Sane ceilings: a damaged file must not turn into an overflow or a long loop here.
        layers = min(number("block_count") ?? 0, 1_024)
        embedding = min(number("embedding_length") ?? 0, 1 << 20)
        trainedContext = min(number("context_length") ?? 0, 1 << 32)
        experts = min(number("expert_count") ?? 0, 1 << 16)
        expertsUsed = min(number("expert_used_count") ?? 0, experts)
        if case .list(_, let count, _)? = file["tokenizer.ggml.tokens"] {
            vocabulary = count
        } else {
            vocabulary = min(number("vocab_size") ?? 0, 1 << 24)
        }

        window = min(number("attention.sliding_window") ?? 0, 1 << 32)
        let pattern = file["\(arch).attention.sliding_window_pattern"]
        let everyNth = min(pattern?.whole ?? Self.usualPattern[arch] ?? 0, 1 << 16)
        let shared = min(number("attention.shared_kv_layers") ?? 0, layers)
        for layer in 0..<Int(layers - shared) {
            let heads = perLayer("attention.head_count", layer) ?? 0
            let kept = min(perLayer("attention.head_count_kv", layer) ?? heads, 1 << 16)
            guard kept > 0 else { continue }
            var windowed = false
            if window > 0 {
                if case .list(_, _, let first)? = pattern {
                    windowed = layer < first.count && first[layer].whole == 1
                } else if everyNth > 0 {
                    windowed = UInt64(layer) % everyNth < everyNth - 1
                }
            }
            let usual = heads > 0 ? embedding / heads : 0
            func size(_ key: String) -> UInt64 {
                min((windowed ? number("attention.\(key)_swa") : nil) ?? number("attention.\(key)") ?? usual, 1 << 20)
            }
            // Two bytes per number, llama.cpp's default.
            let bytes = kept * (size("key_length") + size("value_length")) * 2
            if windowed { windowBytes += bytes } else { fullBytes += bytes }
        }
    }

    /// How often a layer sees everything, for files that don't say. From llama.cpp's own defaults.
    private static let usualPattern: [String: UInt64] = [
        "gemma2": 2, "gemma3": 6, "gemma3n": 5, "cohere2": 4, "cohere2moe": 4, "exaone4": 4, "exaone-moe": 4,
        "afmoe": 4, "gpt-oss": 2, "olmo2": 4, "smallthinker": 4, "llama4": 4, "plamo3": 8, "mellum": 4,
    ]

    func conversationBytes(context: UInt64) -> UInt64 {
        // llama.cpp keeps the window plus one batch of 512, rounded up to 256.
        let windowed = min(context, (window + 512 + 255) / 256 * 256)
        return Self.times(fullBytes, context) + Self.times(windowBytes, windowed)
    }

    /// A product that stops at 2^60 instead of overflowing on absurd numbers.
    static func times(_ a: UInt64, _ b: UInt64) -> UInt64 {
        let (product, overflow) = a.multipliedReportingOverflow(by: b)
        return overflow ? 1 << 60 : min(product, 1 << 60)
    }

    /// Room for the arithmetic itself. Matched to what llama.cpp reports for six common shapes.
    func workingBytes(context: UInt64) -> UInt64 {
        vocabulary * 2_048 + embedding * 11_776 + Self.times(context, 1_280) + (200 << 20)
    }
}

/// How many bytes the computer has to read for each new token.
struct ReadingLoad: Equatable {
    var bytes: UInt64
    var layers: UInt64

    init(bytes: UInt64, layers: UInt64) {
        self.bytes = bytes
        self.layers = layers
    }

    init(tensors: [Tensor], shape: ModelShape) {
        let ownOutput = tensors.contains { $0.name == "output.weight" }
        var total = 0.0
        for tensor in tensors {
            let size = Double(tensor.bytes ?? 0)
            // The word table is looked up, not read through, unless it doubles as the output.
            if tensor.name == "token_embd.weight" && ownOutput { continue }
            if tensor.name.hasPrefix("v.") || tensor.name.hasPrefix("mm.") { continue }
            if tensor.name.contains("_exps."), shape.experts > 0, shape.expertsUsed > 0 {
                total += size * Double(shape.expertsUsed) / Double(shape.experts)
            } else {
                total += size
            }
        }
        bytes = UInt64(min(total, 1e15))
        layers = shape.layers
    }
}

public enum SpeedEstimate {
    /// Tokens a second when nothing else is running: the bytes to read per token over the memory's
    /// speed, plus a fixed cost per layer. The two constants were tuned on 96 published llama.cpp
    /// measurements of a 7B model; docs/SPEED.md has the numbers and how far off this can be.
    static func typical(_ load: ReadingLoad, chip: String, bandwidth: Double) -> Double? {
        guard load.bytes > 0, bandwidth > 0 else { return nil }
        let recent = ["M5", "M6"].contains { chip.contains($0) }
        let reading = Double(load.bytes) / (bandwidth * 1e9 * 0.935)
        let perLayer = recent ? 0.000_09 : 0.000_18
        return 1 / (reading + perLayer * Double(load.layers))
    }

    static func range(_ load: ReadingLoad, on mac: MacInfo) -> (slowest: Double, fastest: Double)? {
        guard let bandwidth = mac.bandwidth, let typical = typical(load, chip: mac.chip, bandwidth: bandwidth) else { return nil }
        // Without a published chip speed the guess is weaker, so the range is wider.
        return mac.appleSilicon ? (typical * 0.65, typical * 1.1) : (typical * 0.4, typical * 1.0)
    }
}

public enum FitCheck {
    static func fit(shape: ModelShape, weights: UInt64, load: ReadingLoad, context: UInt64, on mac: MacInfo) -> Fit {
        var fit = Fit(context: context, weights: weights, conversation: shape.conversationBytes(context: context),
                      working: shape.workingBytes(context: context), verdict: .tooBig, busy: false)
        let need = fit.total
        if need <= mac.comfortable {
            fit.verdict = need <= mac.comfortable / 100 * 85 ? .fits : .tight
            fit.busy = mac.free > 0 && need > mac.free
            if let range = SpeedEstimate.range(load, on: mac) {
                (fit.slowest, fit.fastest) = range
            }
        } else if need <= mac.afterSystem {
            // Apple Silicon only: part of the model has to run on the processor instead.
            fit.verdict = .slow
        }
        return fit
    }

    /// The conversation lengths worth offering, up to what the model was trained for.
    static func choices(trained: UInt64) -> [UInt64] {
        let usual: [UInt64] = [4_096, 8_192, 16_384, 32_768, 65_536, 131_072, 262_144, 524_288, 1_048_576]
        guard trained > 0 else { return [4_096, 8_192] }
        guard trained > 4_096 else { return [trained] }
        var list = usual.filter { $0 < trained }
        list.append(trained)
        return list
    }

    /// Long enough for a real chat, short enough to leave memory alone.
    static func suggested(_ fits: [Fit]) -> Int {
        let good = fits.lastIndex { $0.verdict == .fits && $0.context <= 16_384 }
        return good ?? fits.lastIndex { $0.verdict == .tight && $0.context <= 8_192 } ?? 0
    }

    /// The largest file that would still fit, for people whose first try is too big.
    static func largestFile(shape: ModelShape, on mac: MacInfo) -> UInt64? {
        let context = min(shape.trainedContext > 0 ? shape.trainedContext : 4_096, 4_096)
        let other = shape.conversationBytes(context: context) + shape.workingBytes(context: context)
        let room = mac.comfortable / 100 * 95
        return room > other + (256 << 20) ? room - other : nil
    }
}
