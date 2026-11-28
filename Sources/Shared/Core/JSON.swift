import Foundation

/// A loosely typed JSON value. The server's answers grow fields over time;
/// reading them through this keeps the app working when they do, instead of
/// failing a whole screen on one renamed key.
enum JSON: Hashable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSON])
    case object([String: JSON])

    init(data: Data) throws {
        let obj = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        self = JSON(any: obj)
    }

    init(any: Any?) {
        switch any {
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { self = .bool(n.boolValue) } else { self = .number(n.doubleValue) }
        case let s as String: self = .string(s)
        case let a as [Any]: self = .array(a.map { JSON(any: $0) })
        case let d as [String: Any]: self = .object(d.mapValues { JSON(any: $0) })
        default: self = .null
        }
    }

    subscript(key: String) -> JSON {
        if case .object(let d) = self { return d[key] ?? .null }
        return .null
    }

    subscript(index: Int) -> JSON {
        if case .array(let a) = self, a.indices.contains(index) { return a[index] }
        return .null
    }

    var string: String? {
        switch self {
        case .string(let s): return s
        case .number(let n):
            if n.rounded() == n && abs(n) < 1e15 { return String(Int64(n)) }
            return String(format: "%.2f", n)
        case .bool(let b): return b ? "yes" : "no"
        default: return nil
        }
    }

    var text: String { string ?? "" }

    var double: Double? {
        switch self {
        case .number(let n): return n
        case .string(let s): return Double(s)
        case .bool(let b): return b ? 1 : 0
        default: return nil
        }
    }

    var int: Int? { double.map { Int($0) } }

    var bool: Bool? {
        switch self {
        case .bool(let b): return b
        case .number(let n): return n != 0
        case .string(let s): return ["1", "true", "yes", "on"].contains(s.lowercased())
        default: return nil
        }
    }

    var isTrue: Bool { bool ?? false }
    var array: [JSON] { if case .array(let a) = self { return a }; return [] }
    var object: [String: JSON] { if case .object(let d) = self { return d }; return [:] }
    var isNull: Bool { if case .null = self { return true }; return false }

    /// Back to Foundation types, for showing raw data or re-sending it.
    var any: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .number(let n): return n
        case .string(let s): return s
        case .array(let a): return a.map { $0.any }
        case .object(let d): return d.mapValues { $0.any }
        }
    }

    var pretty: String {
        guard JSONSerialization.isValidJSONObject(any),
              let d = try? JSONSerialization.data(withJSONObject: any, options: [.prettyPrinted, .sortedKeys]),
              let s = String(data: d, encoding: .utf8) else { return text }
        return s
    }
}

enum Fmt {
    static func bytes(_ v: Double?) -> String {
        guard let v, v > 0 else { return "0 B" }
        return ByteCountFormatter.string(fromByteCount: Int64(v), countStyle: .binary)
    }

    /// Rates in bits per second, like the panel.
    static func bitrate(_ bytesPerSec: Double?) -> String {
        let b = (bytesPerSec ?? 0) * 8
        if b < 1000 { return String(format: "%.0f b/s", b) }
        if b < 1e6 { return String(format: b < 1e4 ? "%.1f kb/s" : "%.0f kb/s", b / 1e3) }
        if b < 1e9 { return String(format: b < 1e7 ? "%.2f Mb/s" : "%.1f Mb/s", b / 1e6) }
        return String(format: "%.2f Gb/s", b / 1e9)
    }

    static func rate(_ bytesPerSec: Double?) -> String {
        let b = bytesPerSec ?? 0
        if b < 1024 { return String(format: "%.0f B/s", b) }
        if b < 1_048_576 { return String(format: "%.0f KB/s", b / 1024) }
        return String(format: b < 10_485_760 ? "%.1f MB/s" : "%.0f MB/s", b / 1_048_576)
    }

    static func date(_ ts: Double?) -> String {
        guard let ts, ts > 0 else { return "—" }
        return Date(timeIntervalSince1970: ts).formatted(date: .abbreviated, time: .shortened)
    }

    static func ago(_ ts: Double?) -> String {
        guard let ts, ts > 0 else { return "never" }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f.localizedString(for: Date(timeIntervalSince1970: ts), relativeTo: Date())
    }

    static func duration(_ secs: Double?) -> String {
        guard let s = secs, s >= 0 else { return "" }
        if s < 60 { return "\(Int(s)) s" }
        if s < 3600 { return "\(Int((s / 60).rounded())) min" }
        let h = Int(s / 3600), m = Int((s.truncatingRemainder(dividingBy: 3600) / 60).rounded())
        return m > 0 ? "\(h) h \(m) min" : "\(h) h"
    }
}
