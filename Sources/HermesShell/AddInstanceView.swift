import SwiftUI

/// Adds or edits a Gateway connection. Retired instances remain readable.
struct AddInstanceView: View {
    @ObservedObject var app: AppState
    let onClose: () -> Void
    /// Edit mode uses an immutable identity, not a potentially shifted index.
    private let editingID: UUID?

    @State private var name: String
    @State private var baseURL: String
    private let legacyConnection: Bool
    @State private var apiKey = ""
    @State private var errorText: String?
    @State private var saving = false
    @State private var saveTask: Task<Void, Never>?

    init(app: AppState, editing: HermesInstance? = nil, onClose: @escaping () -> Void) {
        self.app = app
        self.editingID = editing?.id
        self.onClose = onClose
        _name = State(initialValue: editing?.name ?? "")
        _baseURL = State(initialValue: editing?.baseURL ?? "")
        legacyConnection = editing?.backend == .webui
    }

    var body: some View {
        NavigationStack {
            Form {
                if legacyConnection {
                    Section {
                        Text("此实例使用旧连接方式。请另行添加 Gateway 实例；原配置和本地聊天记录暂时保留。")
                            .font(.footnote)
                    }
                }

                Section {
                    TextField("实例名称", text: $name)
                    TextField("https://网关地址:8642", text: $baseURL)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                } header: { Text("地址") }
                  footer: {
                    Text("填写 Hermes Gateway 的地址和端口。")
                }

                if !legacyConnection {
                    Section {
                        SecureField(editingID == nil
                                    ? "Gateway 访问密钥"
                                    : "新访问密钥（留空不变）",
                                    text: $apiKey)
                            // Gateway API keys are not website passwords.
                            // Avoid offering iOS Passwords save/autofill during
                            // new instance setup (same policy as Gateway login).
                            .textContentType(nil)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                     // No WebUI fallback field for newly created Gateway instances.
                    } header: { Text("访问凭证") }
                      footer: {
                        if editingID != nil {
                            Text("不填写则保留钥匙串中的原密钥；更改网关地址必须重新输入密钥。新地址或新密钥会在保存前验证。更换账号密钥会轮换旧账号缓存。")
                        } else {
                            Text("使用附件前，请在网关启用文件服务。网关暂不支持归档或从指定消息建立分支。")
                        }
                    }

                }

                if let errorText {
                    Section {
                        Text(errorText).font(.caption).foregroundStyle(AppTheme.danger)
                    }
                }
            }
            .navigationTitle(editingID == nil ? "添加实例" : "编辑实例")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { saveTask?.cancel(); onClose() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "正在验证…" : (editingID == nil ? "添加" : "保存")) { submit() }
                        .fontWeight(.medium)
                        .disabled(saving || legacyConnection)
                }
            }
        }
        .interactiveDismissDisabled(saving)
    }

    private func submit() {
        guard !saving, !legacyConnection else { return }
        errorText = nil
        if let editingID {
            saving = true
            saveTask = Task {
                let result = await app.editInstance(
                    id: editingID, name: name, url: baseURL,
                    replacementAPIKey: apiKey)
                guard !Task.isCancelled else { return }
                saving = false
                saveTask = nil
                switch result {
                case .success: onClose()
                case .failure(let message): errorText = message
                }
            }
            return
        }
        let result = app.addInstance(name: name, url: baseURL, backend: .gateway,
                                     apiKey: apiKey, webuiBaseURL: "")
        switch result {
        case .success: onClose()
        case .failure(let message): errorText = message
        }
    }
}
