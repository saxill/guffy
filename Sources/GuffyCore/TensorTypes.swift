/// How ggml stores numbers: `block` numbers take `bytes` bytes.
/// Copied from ggml's own table (llama.cpp b13171, gguf-py/gguf/constants.py).
public struct TensorType: Equatable, Sendable {
    public let name: String
    public let block: UInt64
    public let bytes: UInt64

    public static func find(_ id: UInt32) -> TensorType? { table[id] }

    private static let table: [UInt32: TensorType] = [
        0: .init(name: "F32", block: 1, bytes: 4),
        1: .init(name: "F16", block: 1, bytes: 2),
        2: .init(name: "Q4_0", block: 32, bytes: 18),
        3: .init(name: "Q4_1", block: 32, bytes: 20),
        6: .init(name: "Q5_0", block: 32, bytes: 22),
        7: .init(name: "Q5_1", block: 32, bytes: 24),
        8: .init(name: "Q8_0", block: 32, bytes: 34),
        9: .init(name: "Q8_1", block: 32, bytes: 36),
        10: .init(name: "Q2_K", block: 256, bytes: 84),
        11: .init(name: "Q3_K", block: 256, bytes: 110),
        12: .init(name: "Q4_K", block: 256, bytes: 144),
        13: .init(name: "Q5_K", block: 256, bytes: 176),
        14: .init(name: "Q6_K", block: 256, bytes: 210),
        15: .init(name: "Q8_K", block: 256, bytes: 292),
        16: .init(name: "IQ2_XXS", block: 256, bytes: 66),
        17: .init(name: "IQ2_XS", block: 256, bytes: 74),
        18: .init(name: "IQ3_XXS", block: 256, bytes: 98),
        19: .init(name: "IQ1_S", block: 256, bytes: 50),
        20: .init(name: "IQ4_NL", block: 32, bytes: 18),
        21: .init(name: "IQ3_S", block: 256, bytes: 110),
        22: .init(name: "IQ2_S", block: 256, bytes: 82),
        23: .init(name: "IQ4_XS", block: 256, bytes: 136),
        24: .init(name: "I8", block: 1, bytes: 1),
        25: .init(name: "I16", block: 1, bytes: 2),
        26: .init(name: "I32", block: 1, bytes: 4),
        27: .init(name: "I64", block: 1, bytes: 8),
        28: .init(name: "F64", block: 1, bytes: 8),
        29: .init(name: "IQ1_M", block: 256, bytes: 56),
        30: .init(name: "BF16", block: 1, bytes: 2),
        34: .init(name: "TQ1_0", block: 256, bytes: 54),
        35: .init(name: "TQ2_0", block: 256, bytes: 66),
        39: .init(name: "MXFP4", block: 32, bytes: 17),
        40: .init(name: "NVFP4", block: 64, bytes: 36),
        41: .init(name: "Q1_0", block: 128, bytes: 18),
        42: .init(name: "Q2_0", block: 64, bytes: 18),
        43: .init(name: "F8_E4M3", block: 1, bytes: 1),
    ]
}

/// The label a model is known by ("Q4_K_M"), from `general.file_type`.
func fileTypeName(_ id: UInt64) -> String? {
    let names: [UInt64: String] = [
        0: "F32", 1: "F16", 2: "Q4_0", 3: "Q4_1", 7: "Q8_0", 8: "Q5_0", 9: "Q5_1",
        10: "Q2_K", 11: "Q3_K_S", 12: "Q3_K_M", 13: "Q3_K_L", 14: "Q4_K_S", 15: "Q4_K_M",
        16: "Q5_K_S", 17: "Q5_K_M", 18: "Q6_K", 19: "IQ2_XXS", 20: "IQ2_XS", 21: "Q2_K_S",
        22: "IQ3_XS", 23: "IQ3_XXS", 24: "IQ1_S", 25: "IQ4_NL", 26: "IQ3_S", 27: "IQ3_M",
        28: "IQ2_S", 29: "IQ2_M", 30: "IQ4_XS", 31: "IQ1_M", 32: "BF16", 36: "TQ1_0",
        37: "TQ2_0", 38: "MXFP4", 39: "NVFP4", 40: "Q1_0", 41: "Q2_0", 42: "F8_E4M3",
    ]
    return names[id]
}
