import Foundation

enum ChatSlashCommand {
    enum Kind: Equatable {
        case compress
        case reset
        case other(String)
    }

    struct Match: Equatable {
        let kind: Kind
        let name: String
        let arguments: String
    }

    struct Suggestion: Identifiable, Equatable {
        let command: String
        let summary: String
        let insertion: String
        var id: String { command }
    }

    static let suggestions: [Suggestion] = [
        Suggestion(command: "/compress", summary: "请求服务端压缩当前上下文",
                   insertion: "/compress "),
        Suggestion(command: "/compact", summary: "compact 的别名，由服务端解释",
                   insertion: "/compact "),
        Suggestion(command: "/clear", summary: "请求服务端清空或重置上下文",
                   insertion: "/clear "),
        Suggestion(command: "/new", summary: "请求服务端开始新的上下文",
                   insertion: "/new "),
        Suggestion(command: "/reset", summary: "请求服务端重置当前上下文",
                   insertion: "/reset ")
    ]

    static func menuSuggestions(for text: String, caretUTF16Offset: Int) -> [Suggestion] {
        let ns = text as NSString
        guard ns.length > 0, caretUTF16Offset >= 0, caretUTF16Offset <= ns.length else { return [] }
        let boundary = String.Index(utf16Offset: caretUTF16Offset, in: text)
        let prefix = String(text[..<boundary])
        guard prefix.hasPrefix("/"), !prefix.contains(where: \.isWhitespace) else { return [] }
        let needle = String(prefix.dropFirst()).lowercased()
        guard !needle.isEmpty else { return suggestions }
        return suggestions.filter {
            $0.command.dropFirst().lowercased().hasPrefix(needle)
                || $0.summary.localizedCaseInsensitiveContains(needle)
        }
    }

    static func parse(_ text: String) -> Match? {
        guard text.first == "/" else { return nil }
        let body = text.dropFirst()
        guard let first = body.first, first.isASCII, first.isLetter else { return nil }

        var name = ""
        var rest = ""
        var consumed = 0
        for character in body {
            if character.isWhitespace || character == "/" { break }
            name.append(character)
            consumed += 1
        }
        if body.count > consumed, body[body.index(body.startIndex, offsetBy: consumed)] == "/" {
            return nil
        }
        if consumed < body.count {
            rest = String(body.dropFirst(consumed))
        }
        guard !name.isEmpty else { return nil }
        let lowered = name.lowercased()
        let arguments = rest.trimmingCharacters(in: .whitespacesAndNewlines)

        switch lowered {
        case "compress", "compact": return Match(kind: .compress, name: "/" + lowered, arguments: arguments)
        case "clear", "new", "reset": return Match(kind: .reset, name: "/" + lowered, arguments: arguments)
        default: return Match(kind: .other(lowered), name: "/" + lowered, arguments: arguments)
        }
    }

    static func submissionNotice(for match: Match) -> String? {
        switch match.kind {
        case .compress:
            return "已提交 \(match.name)，正在等待服务端处理上下文。"
        case .reset:
            return "已提交 \(match.name)，等待服务端返回结果。"
        case .other:
            return "已提交 \(match.name)。该命令由服务端解释，客户端不做处理。"
        }
    }

    static func noEffectNotice(for match: Match) -> String {
        switch match.kind {
        case .compress:
            return "服务端未报告上下文压缩结果。该命令由服务端 agent 执行；若当前网关版本不支持，客户端无法代为压缩。"
        case .reset:
            return "服务端未报告重置结果。该命令由服务端 agent 执行；若当前网关版本不支持，客户端无法代为处理。"
        case .other(let name):
            return "服务端未对 \(name) 给出结果。该命令由服务端 agent 解释。"
        }
    }
}
