import Foundation

/// Sentences shared by the terminal and the popup, so both say the same thing.
public enum Words {
    /// The size a Mac is sold with: 16 GB is 16 × 1024 × 1024 × 1024 bytes. Everything else counts in
    /// thousands, the way Finder and download pages do, so a model has one size everywhere.
    public static func installed(_ bytes: UInt64) -> String {
        String(format: "%.0f GB", Double(bytes) / Double(1 << 30))
    }

    public static func speed(_ fit: Fit) -> String? {
        guard let low = fit.slowest, let high = fit.fastest else { return nil }
        if low >= 150 { return "more than 150 tokens a second" }
        func round(_ x: Double) -> String { String(format: high < 10 ? "%.1f" : "%.0f", x) }
        return "\(round(low)) to \(round(high)) tokens a second"
    }

    public static func headline(_ fit: Fit) -> String {
        switch fit.verdict {
        case .fits: return "Fits this Mac"
        case .tight: return "Just fits this Mac"
        case .slow: return "Fits, but it will be slow"
        case .tooBig: return "Too big for this Mac"
        }
    }

    public static func line(_ fit: Fit) -> String {
        let context = "\(grouped(fit.context)) tokens".padding(toLength: 17, withPad: " ", startingAt: 0)
        let verdict = headline(fit).replacingOccurrences(of: " for this Mac", with: "").replacingOccurrences(of: " this Mac", with: "").padding(toLength: 26, withPad: " ", startingAt: 0)
        return "\(context) needs \(size(fit.total).padding(toLength: 8, withPad: " ", startingAt: 0)) \(verdict)"
            + (speed(fit).map { "about \($0) (estimate)" } ?? "")
    }

    /// File sizes count in thousands, the way Finder shows them.
    public static func size(_ bytes: UInt64) -> String {
        let units: [(Double, String)] = [(1e12, "TB"), (1e9, "GB"), (1e6, "MB"), (1e3, "KB")]
        for (scale, unit) in units where Double(bytes) >= scale {
            let value = Double(bytes) / scale
            return String(format: value < 10 ? "%.1f %@" : "%.0f %@", value, unit)
        }
        return "\(bytes) bytes"
    }

    static func count(_ n: UInt64) -> String {
        let units: [(Double, String)] = [(1e12, "trillion"), (1e9, "billion"), (1e6, "million"), (1e3, "thousand")]
        for (scale, unit) in units where Double(n) >= scale {
            let value = Double(n) / scale
            return String(format: value < 100 ? "%.1f %@" : "%.0f %@", value, unit)
        }
        return String(n)
    }

    static func grouped(_ n: UInt64) -> String {
        var out = ""
        for (i, digit) in String(n).reversed().enumerated() {
            if i > 0 && i % 3 == 0 { out.append(",") }
            out.append(digit)
        }
        return String(out.reversed())
    }
}
