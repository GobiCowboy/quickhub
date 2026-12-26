import SwiftUI
import AppKit
import UserNotifications

// MARK: - 统一命令执行调度（点击与键盘回车共用）

enum CommandExecutionDispatcher {
    static func run(_ item: CommandItem, onClose: (() -> Void)?, onFinish: (() -> Void)? = nil) {
        onClose?()

        let selection = AppDelegate.shared?.getSavedFinderSelection() ?? []
        let context = AppDelegate.shared?.buildExecutionContext() ?? ExecutionContext(
            filePath: selection.first?.path,
            selectedPaths: selection.map(\.path),
            directory: FinderService.shared.getCurrentDirectory()
        )

        print("[CommandExecutionDispatcher] 执行命令: \(item.name)")
        print("[CommandExecutionDispatcher] 保存的选择: \(selection.map { $0.lastPathComponent })")
        print("[CommandExecutionDispatcher] context.filePath: \(context.filePath ?? "nil")")
        print("[CommandExecutionDispatcher] context.directory: \(context.directory)")
        print("[CommandExecutionDispatcher] context.fileName: \(context.fileName ?? "nil")")

        Task {
            do {
                let result = try await CommandExecutor.shared.execute(item, context: context)
                let cancelledTexts = Set([localized("executor.cancelled"), localized("common.cancel"), localized("executor.search_cancelled")])
                if result.success {
                    if !result.output.isEmpty {
                        await MainActor.run {
                            ActionFeedbackHUD.shared.show(message: result.output, isError: false)
                        }
                    }
                    showNotification(title: DefaultItemNameMapping.localizedItemName(item.name), message: result.output)
                } else {
                    print("[CommandExecutionDispatcher] 执行失败: \(result.output)")
                    if !result.output.isEmpty && !cancelledTexts.contains(result.output) {
                        await MainActor.run {
                            ActionFeedbackHUD.shared.show(message: result.output, isError: true)
                        }
                    }
                }
            } catch {
                print("[CommandExecutionDispatcher] 执行异常: \(error)")
                await MainActor.run {
                    ActionFeedbackHUD.shared.show(message: error.localizedDescription, isError: true)
                }
                showNotification(title: localized("notification.execution_failed"), message: error.localizedDescription)
            }
            await MainActor.run {
                onFinish?()
            }
        }
    }

    private static func showNotification(title: String, message: String) {
        let settings = StorageService.shared.loadConfig().settings
        guard settings.showNotifications else { return }

        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            if granted {
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = message
                let request = UNNotificationRequest(
                    identifier: UUID().uuidString,
                    content: content,
                    trigger: nil
                )
                center.add(request)
            }
        }
    }
}

// MARK: - 命令项行

struct CommandItemRow: View {
    let item: CommandItem
    let isHovered: Bool
    var onHover: ((Bool) -> Void)?
    var onClose: (() -> Void)?
    var onExecute: (() -> Void)? = nil
    @State private var isExecuting = false
    private let hoverTint = Color(nsColor: .controlAccentColor).opacity(0.92)

    var body: some View {
        HStack(spacing: 8) {
            CommandIconChip(item: item, isSelected: isHovered, size: 16)

            Text(DefaultItemNameMapping.localizedItemName(item.name))
                .font(.system(size: 11.5, weight: .regular))
                .foregroundStyle(isHovered ? .white : .primary)
                .lineLimit(1)

            Spacer()

            if isExecuting {
                ProgressView()
                    .controlSize(.small)
            } else if isHovered {
                Text("↵")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
        .frame(minHeight: 26)
        .padding(.horizontal, 11)
        .padding(.vertical, 1.5)
        .background(hoverGlassBackground)
        .contentShape(Rectangle())
        .onHover { hovering in
            onHover?(hovering)
        }
        .onTapGesture {
            if let onExecute {
                onExecute()
            } else {
                isExecuting = true
                CommandExecutionDispatcher.run(item, onClose: onClose) {
                    isExecuting = false
                }
            }
        }
        .disabled(isExecuting)
        .animation(.easeOut(duration: 0.10), value: isHovered)
    }

    @ViewBuilder
    private var hoverGlassBackground: some View {
        if isHovered {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(hoverTint)
        } else {
            Color.clear
        }
    }
}
