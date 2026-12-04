import Foundation

enum InlineImageKind {
    static func pathExtension(_ raw: String) -> String {
        var value = raw
        if let hash = value.firstIndex(of: "#") { value = String(value[..<hash]) }
        if let query = value.firstIndex(of: "?") { value = String(value[..<query]) }
        return (value as NSString).pathExtension.lowercased()
    }

    static func isRaster(_ raw: String) -> Bool {
        !AttachmentKind.mime(forPathExtension: pathExtension(raw)).isEmpty
    }

    static func isHTTP(_ raw: String) -> Bool {
        guard let scheme = URL(string: raw)?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    static func hasUnsafeScheme(_ raw: String) -> Bool {
        guard let scheme = URL(string: raw)?.scheme, !scheme.isEmpty else { return false }
        let lowered = scheme.lowercased()
        return lowered != "http" && lowered != "https"
    }
}

enum ExternalInlineImageURLPolicy {
    static func mayRequest(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let rawHost = url.host?.lowercased(), !rawHost.isEmpty,
              url.user == nil, url.password == nil else { return false }
        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" || host == "localhost.localdomain"
            || host.hasSuffix(".localhost") || host.hasSuffix(".local")
            || host.hasSuffix(".lan") || host.hasSuffix(".internal") {
            return false
        }
        if host.contains(":") { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        if labels.contains(where: { $0.lowercased().hasPrefix("0x") }) { return false }
        if host.allSatisfy({ $0.isNumber || $0 == "." }) {
            guard labels.count == 4 else { return false }
            let octets = labels.compactMap { Int($0) }
            guard octets.count == 4,
                  octets.allSatisfy({ (0...255).contains($0) }),
                  zip(labels, octets).allSatisfy({ String($0.1) == String($0.0) })
                  else { return false }
            let a = octets[0], b = octets[1]
            return !(a == 0 || a == 10 || a == 127 || a >= 224
                || (a == 172 && (16...31).contains(b))
                || (a == 192 && b == 168)
                || (a == 169 && b == 254)
                || (a == 100 && (64...127).contains(b))
                || (a == 198 && (18...19).contains(b)))
        }
        return true
    }
}
