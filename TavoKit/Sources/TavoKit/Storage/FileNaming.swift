import Foundation

/// File names are readable labels derived from entity names; the JSON `name` stays authoritative.
/// Names are reduced to lowercase ASCII letters, digits and hyphens, which rules out traversal,
/// hidden files and case or Unicode-normalization collisions on APFS by construction.
enum FileNaming {
    static let requestSuffix = ".request.json"
    static let environmentSuffix = ".env.json"
    /// Root-level directory holding environment files; never loaded as a folder.
    static let environmentsDirectory = "environments"

    static func slug(for name: String, fallback: String = "request") -> String {
        let latin = name.applyingTransform(.toLatin, reverse: false) ?? name
        let folded = latin.applyingTransform(.stripDiacritics, reverse: false) ?? latin
        var slug = ""
        var pendingHyphen = false
        for scalar in folded.lowercased().unicodeScalars {
            if ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) {
                if pendingHyphen && !slug.isEmpty { slug.append("-") }
                pendingHyphen = false
                slug.unicodeScalars.append(scalar)
            } else {
                pendingHyphen = true
            }
        }
        let trimmed = String(slug.prefix(64)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? fallback : trimmed
    }

    /// A request file name that does not collide (case-insensitively) with `existing`.
    static func requestFileName(for name: String, id: UUID, existing: Set<String>) -> String {
        uniqueName(for: name, id: id, suffix: requestSuffix, fallback: "request", existing: existing)
    }

    static func environmentFileName(for name: String, id: UUID, existing: Set<String>) -> String {
        uniqueName(for: name, id: id, suffix: environmentSuffix, fallback: "environment", existing: existing)
    }

    /// A folder directory name; `environments` is reserved at the collection root.
    static func folderDirectoryName(for name: String, id: UUID, existing: Set<String>, atRoot: Bool) -> String {
        uniqueName(for: name, id: id, suffix: "", fallback: "folder", existing: atRoot ? existing.union([environmentsDirectory]) : existing)
    }

    private static func uniqueName(for name: String, id: UUID, suffix: String, fallback: String, existing: Set<String>) -> String {
        let taken = Set(existing.map { $0.lowercased() })
        let base = slug(for: name, fallback: fallback)
        let candidates = [
            base + suffix,
            "\(base)-\(id.uuidString.prefix(8).lowercased())" + suffix,
            "\(base)-\(id.uuidString.lowercased())" + suffix,
        ]
        return candidates.first { !taken.contains($0) } ?? candidates[2]
    }
}
