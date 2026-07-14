import Foundation

/// Ways a name-only collision can be retained without replacing either file.
public enum CollisionRenameStrategy: Equatable, Sendable {
    /// Appends the first available positive number, for example `IMG_1-2.HEIC`.
    case sequence
    /// Appends a stable UTC timestamp. A sequence is added if that also exists.
    case timestamp(Date)
    /// Appends a filesystem-safe, stable representation of the source identifier.
    case sourceIdentifier(String)
}

/// Resolves destination names using macOS-style case/diacritic-insensitive
/// comparisons. It never creates, removes, or replaces a file.
public struct CollisionNameResolver {
    private let files: FileManager

    public init(files: FileManager = .default) {
        self.files = files
    }

    public func destination(
        for originalFilename: String,
        in directory: URL,
        strategy: CollisionRenameStrategy
    ) throws -> URL {
        let original = Self.sanitizedFilename(originalFilename)
        let occupied = try occupiedKeys(in: directory)
        if !occupied.contains(Self.collisionKey(original)) {
            return directory.appendingPathComponent(original, isDirectory: false)
        }

        let baseSuffix: String
        switch strategy {
        case .sequence:
            baseSuffix = ""
        case .timestamp(let date):
            baseSuffix = "-" + Self.timestamp(date)
        case .sourceIdentifier(let identifier):
            baseSuffix = "-" + Self.sanitizedSuffix(identifier)
        }

        var ordinal = strategy == .sequence ? 2 : 1
        while true {
            let suffix: String
            if strategy == .sequence {
                suffix = "-\(ordinal)"
            } else {
                suffix = ordinal == 1 ? baseSuffix : "\(baseSuffix)-\(ordinal)"
            }
            let candidate = Self.appending(suffix: suffix, to: original)
            if !occupied.contains(Self.collisionKey(candidate)) {
                return directory.appendingPathComponent(candidate, isDirectory: false)
            }
            ordinal += 1
        }
    }

    public static func sanitizedFilename(_ filename: String) -> String {
        // Treat source names as untrusted metadata: discard path traversal and
        // replace separators/control characters that cannot safely be a component.
        let component = URL(fileURLWithPath: filename).lastPathComponent
        let cleaned = component.unicodeScalars.map { scalar -> Character in
            if scalar.value < 0x20 || scalar.value == 0x7f || scalar == "/" || scalar == ":" {
                return "_"
            }
            return Character(String(scalar))
        }
        let value = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty || value == "." || value == ".." ? "Untitled" : value
    }

    private func occupiedKeys(in directory: URL) throws -> Set<String> {
        guard files.fileExists(atPath: directory.path) else { return [] }
        return Set(try files.contentsOfDirectory(atPath: directory.path).map(Self.collisionKey))
    }

    private static func collisionKey(_ filename: String) -> String {
        filename.folding(
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
    }

    private static func appending(suffix: String, to filename: String) -> String {
        let url = URL(fileURLWithPath: filename)
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        return ext.isEmpty ? stem + suffix : stem + suffix + "." + ext
    }

    private static func sanitizedSuffix(_ identifier: String) -> String {
        let value = identifier.unicodeScalars.map { scalar -> Character in
            let allowed = CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_"
            return allowed ? Character(String(scalar)) : "-"
        }
        let compact = String(value)
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        // Avoid pathological device identifiers producing unusably long names.
        let limited = String(compact.prefix(64))
        return limited.isEmpty ? "source" : limited
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }
}
