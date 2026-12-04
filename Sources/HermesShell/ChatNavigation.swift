import Foundation
import SwiftUI
import UIKit

struct ChatRoute: Hashable {
    let sessionID: String
    let scope: String

    init(sessionID: String, scope: String = ChatRouteScope.current) {
        self.sessionID = sessionID
        self.scope = scope
    }
}

enum ChatRouteScope {
    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var value = ""

        var current: String {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); value = newValue; lock.unlock() }
        }
    }

    private static let box = Box()

    static var current: String {
        get { box.current }
        set { box.current = newValue }
    }
}

struct ChatNavigationView: View {
    let nodes: [ChatNavigationNode]
    var canLoadOlder = false
    var onLoadOlder: (() async -> Void)? = nil
    let onSelect: (String) -> Void
    let onLatest: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var loadingOlder = false

    @State private var selectedKind: ChatNavigationKind?

    private var filtered: [ChatNavigationNode] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return nodes.filter {
            (selectedKind == nil || $0.kind == selectedKind)
                && (needle.isEmpty || $0.preview.localizedCaseInsensitiveContains(needle))
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button(action: onLatest) {
                        Label("回到最新消息", systemImage: "arrow.down.to.line")
                            .frame(minHeight: 44)
                    }
                }

                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            kindChip("全部", kind: nil, count: nodes.count)
                            ForEach(ChatNavigationKind.allCases) { kind in
                                let count = nodes.filter { $0.kind == kind }.count
                                if count > 0 { kindChip(kind.title, kind: kind, count: count) }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }

                Section("关键节点 · \(filtered.count)") {
                    if filtered.isEmpty {
                        ContentUnavailableView(
                            "没有匹配的关键节点",
                            systemImage: "text.magnifyingglass",
                            description: Text(query.isEmpty
                                ? "当前已加载消息中没有此类节点，可继续加载更早历史。"
                                : "试试其他关键词，或加载更早历史。")
                        )
                        .frame(maxWidth: .infinity, minHeight: 130)
                        .listRowBackground(Color.clear)
                    }
                    ForEach(filtered) { node in
                        Button { onSelect(node.id) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Label {
                                    Text(node.preview)
                                } icon: {
                                    Image(systemName: node.kind.icon)
                                }
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                    .lineLimit(3)
                                if let stamp = node.timestamp {
                                    Text(ChatPresentation.timeLabel(
                                        Date(timeIntervalSince1970: stamp)))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("定位到\(node.kind.title)：\(node.preview)")
                    }
                }

                Section {
                    if canLoadOlder, let onLoadOlder {
                        Button {
                            guard !loadingOlder else { return }
                            loadingOlder = true
                            Task {
                                await onLoadOlder()
                                loadingOlder = false
                            }
                        } label: {
                            HStack(spacing: 8) {
                                if loadingOlder {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "clock.arrow.circlepath")
                                }
                                Text(loadingOlder ? "正在加载更早问题…" : "加载更早问题")
                                Spacer()
                            }
                            .frame(minHeight: 44)
                        }
                        .disabled(loadingOlder)
                    } else {
                        Label("已包含当前会话可加载的全部关键节点",
                              systemImage: "checkmark.circle")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("导航范围")
                } footer: {
                    Text("在已加载的消息中查找问题、回答、工具过程和回复中断提示。")
                }
            }
            .searchable(text: $query, prompt: "查找问题")
            .navigationTitle("消息导航")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func kindChip(_ title: String, kind: ChatNavigationKind?, count: Int) -> some View {
        Button {
            selectedKind = kind
        } label: {
            Text("\(title) \(count)")
                .font(.caption.weight(selectedKind == kind ? .semibold : .regular))
                .foregroundStyle(selectedKind == kind ? AppTheme.onAction : Color.secondary)
                .padding(.horizontal, 12)
                .frame(height: 30)
                .background(selectedKind == kind ? AppTheme.action : AppTheme.softFill, in: Capsule())
                .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selectedKind == kind ? .isSelected : [])
    }
}
