import Foundation

struct AttachmentAuthorization: Sendable, Equatable {
    var header: String?
    var requiresBearer = false
    static let anonymous = AttachmentAuthorization(header: nil, requiresBearer: false)
    static func bearer(_ token: String) -> AttachmentAuthorization {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        return AttachmentAuthorization(header: trimmed.isEmpty ? nil : "Bearer \(trimmed)", requiresBearer: true)}
}

struct ChatAttachmentPayload: Equatable, Codable {
    let name: String
    let path: String
    let mime: String
    let size: Int
    let isImage: Bool
    init(name: String, path: String, mime: String, size: Int, isImage: Bool) {
        self.name = name
        self.path = path
        self.mime = mime
        self.size = size
        self.isImage = isImage}
    var jsonObject: [String: Any] { ["name": name, "path": path, "mime": mime, "size": size, "is_image": isImage] }
}

enum AttachmentHistory {
    private static let gatewayFileLine = try? NSRegularExpression(pattern: #"(?m)^\[file:\s*[^\]\n]*\(([^)\n]+)\)\]\s*(?:\r?\n)?"#)
    private static let attachmentPatterns: [NSRegularExpression] = [#"MEDIA:([^\s\)\]]+)"#, #"!\[[^\]\n]*\]\(<?([^\s\)<>]+)>?(?:\s+\"[^\"]*\")?\)"#, #"(?m)^\[file:\s*[^\]\n]*\(([^)\n]+)\)\]\s*$"#].compactMap { try? NSRegularExpression(pattern: $0) }

    static func textWithoutGatewayFileLines(_ text: String) -> String {
        guard let gatewayFileLine else { return text }
        return gatewayFileLine.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "").trimmingCharacters(in: .whitespacesAndNewlines)}

    private static func extractableSource(_ text: String) -> String {
        var fence: Character?
        var fenceWidth = 0
        return text.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            let spaces = line.prefix(while: { $0 == " " }).count
            let trimmed = line.dropFirst(spaces)
            if trimmed.first == ">" { return "" }
            if let marker = trimmed.first, marker == "`" || marker == "~" {
                let width = trimmed.prefix(while: { $0 == marker }).count
                if width >= 3 {
                    if fence == nil {
                        fence = marker
                        fenceWidth = width
                        return ""}
                    if fence == marker && width >= fenceWidth {
                        fence = nil
                        fenceWidth = 0
                        return ""}}}
            return fence != nil || spaces >= 4 ? "" : excludingInlineCode(String(line))
        }.joined(separator: "\n")}

    private static func excludingInlineCode(_ raw: String) -> String {
        var result = ""
        result.reserveCapacity(raw.utf8.count)
        var index = raw.startIndex
        var activeTicks: Int?
        while index < raw.endIndex {
            guard raw[index] == "`" else {
                result.append(activeTicks == nil ? raw[index] : " ")
                index = raw.index(after: index)
                continue}
            var next = index
            while next < raw.endIndex, raw[next] == "`" { next = raw.index(after: next) }
            let width = raw.distance(from: index, to: next)
            if activeTicks == nil { activeTicks = width } else if activeTicks == width { activeTicks = nil }
            result.append(contentsOf: repeatElement(" ", count: width))
            index = next}
        return result}

    static func paths(content: Any?, attachments: Any?) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        func add(_ value: String?) {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty, value.utf8.count <= 8192, !value.hasPrefix("//"), !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }), URLComponents(string: value)?.scheme.map({ ["https", "http"].contains($0.lowercased()) }) ?? true, seen.insert(value).inserted else { return }
            result.append(value)}
        for entry in (attachments as? [Any] ?? []).prefix(100) { if let text = entry as? String { add(text) } else if let entry = entry as? [String: Any] { add((entry["path"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? entry["name"] as? String ?? entry["filename"] as? String) } }
        func scan(_ text: String) {
            let text = Self.extractableSource(String(text.prefix(1_048_576)))
            for expression in attachmentPatterns { for match in expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).prefix(100) { if let range = Range(match.range(at: 1), in: text) { add(String(text[range])) } } }}
        if let text = content as? String { scan(text) }
        for part in (content as? [[String: Any]] ?? []).prefix(100) {
            switch part["type"] as? String {
            case "text", "input_text", "output_text": if let text = part["text"] as? String { scan(text) }
            case "image_url", "input_image": add((part["image_url"] as? [String: Any])?["url"] as? String ?? part["image_url"] as? String)
            case "image": if let source = part["source"] as? [String: Any], source["type"] as? String == "url" { add(source["url"] as? String) }
            default: break}}
        return result}
}
