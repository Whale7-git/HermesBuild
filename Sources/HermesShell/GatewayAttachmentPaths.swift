import Foundation

enum GatewayAttachmentPaths {

    static let webuiMarker = "/.hermes/"

    static func rewrite(_ path: String, gatewayDataPath: String) -> String {
        let root = gatewayDataPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !root.isEmpty else { return path }
        guard let range = path.range(of: webuiMarker) else { return path }
        return "/" + root + "/" + path[range.upperBound...]
    }
}
