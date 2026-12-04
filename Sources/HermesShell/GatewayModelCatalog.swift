import Foundation

enum GatewayModelCatalog {

    static func options(_ data: Data) throws -> ModelCatalog {
        let root = try catalogRoot(data, what: "模型目录")
        if let raw = root["error"], !(raw is NSNull) {
            let text = catalogString(raw)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !text.isEmpty { throw GatewayDecodeError.server(text) }
        }
        guard let providers = root["providers"] as? [Any] else {
            throw GatewayDecodeError.missingArray("模型目录 providers")
        }

        var groups: [[String: Any]] = []
        groups.reserveCapacity(providers.count)
        var indexed = Set<String>()

        for raw in providers {
            guard let provider = raw as? [String: Any] else { continue }
            let models = catalogModels(provider["models"])
            guard !models.isEmpty else { continue }

            let slug = catalogIdentifier(provider["slug"])
            let name = catalogIdentifier(provider["name"])
            let providerID = slug ?? name
            var entries: [[String: Any]] = []
            entries.reserveCapacity(models.count)
            for model in models {
                guard indexed.insert(catalogKey(provider: providerID, model: model)).inserted else { continue }
                entries.append(["id": model, "label": model])
            }
            guard !entries.isEmpty else { continue }
            var group: [String: Any] = ["models": entries]
            if let providerID { group["provider_id"] = providerID }
            group["provider"] = name ?? slug ?? ""
            groups.append(group)
        }

        guard !groups.isEmpty else {
            throw GatewayDecodeError.malformed(
                "模型目录里没有任何可用模型")
        }

        var out: [String: Any] = ["groups": groups]
        if let model = catalogString(root["model"])?.trimmingCharacters(in: .whitespacesAndNewlines),
           !model.isEmpty {
            let provider = catalogIdentifier(root["provider"])
            if indexed.contains(catalogKey(provider: provider, model: model)) {
                out["default_model"] = model
                if let provider { out["active_provider"] = provider }
            }
        }

        do {
            let assembled = try JSONSerialization.data(withJSONObject: out)
            return try ModelCatalog(data: assembled)
        } catch let error as GatewayDecodeError {
            throw error
        } catch {
            throw GatewayDecodeError.malformed("模型目录组装失败")
        }
    }

    static func hasUsableModels(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any],
              let providers = root["providers"] as? [Any] else {
            return false
        }
        for raw in providers {
            guard let provider = raw as? [String: Any] else { continue }
            if !catalogModels(provider["models"]).isEmpty { return true }
        }
        return false
    }
}

// MARK: - 宽松取值

private func catalogRoot(_ data: Data, what: String) throws -> [String: Any] {
    guard let object = try? JSONSerialization.jsonObject(with: data) else {
        throw GatewayDecodeError.malformed("\(what)不是合法 JSON")
    }
    guard let root = object as? [String: Any] else {
        throw GatewayDecodeError.notObject(what)
    }
    return root
}

private func catalogString(_ value: Any?) -> String? {
    guard let value, !(value is NSNull) else { return nil }
    if let text = value as? String { return text }
    if let number = value as? NSNumber { return number.stringValue }
    return nil
}

private func catalogIdentifier(_ value: Any?) -> String? {
    guard let text = catalogString(value)?.trimmingCharacters(in: .whitespacesAndNewlines),
          !text.isEmpty else { return nil }
    return text
}

private func catalogModels(_ value: Any?) -> [String] {
    guard let value, !(value is NSNull), let list = value as? [Any] else { return [] }
    var result: [String] = []
    result.reserveCapacity(list.count)
    for entry in list {
        guard let text = entry as? String else { continue }
        let model = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { continue }
        result.append(model)
    }
    return result
}

private func catalogKey(provider: String?, model: String) -> String {
    (provider ?? "") + "/" + model
}
