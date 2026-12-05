import Foundation

/// File names are readable labels derived from entity names; the JSON `name` stays authoritative.
/// Names are reduced to lowercase ASCII letters, digits and hyphens, which rules out traversal,
/// hidden files and case or Unicode-normalization collisions on APFS by construction.
enum FileNaming {
    static let requestSuffix = ".request.json"

    static func slug(for name: String) -> String {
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
        return trimmed.isEmpty ? "request" : trimmed
    }

    /// A request file name that does not collide (case-insensitively) with `existing`.
    static func requestFileName(for name: String, id: UUID, existing: Set<String>) -> String {
        let taken = Set(existing.map { $0.lowercased() })
        let base = slug(for: name)
        let candidates = [
            base + requestSuffix,
            "\(base)-\(id.uuidString.prefix(8).lowercased())" + requestSuffix,
            "\(base)-\(id.uuidString.lowercased())" + requestSuffix,
        ]
        return candidates.first { !taken.contains($0) } ?? candidates[2]
    }
}
