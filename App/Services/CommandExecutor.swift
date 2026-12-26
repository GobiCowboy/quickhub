import Foundation
import AppKit
import AVFoundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// 命令执行器
class CommandExecutor: CommandExecutorProtocol {
    static let shared = CommandExecutor()

    private init() {}

    func dismissFileInfoPanel() {
        MainActor.assumeIsolated {
            InternalFileInfoPresenter.shared.dismiss()
        }
    }

    /// 执行命令
    func execute(_ item: CommandItem, context: ExecutionContext) async throws -> ExecutionResult {
        switch item.type {
        case .shell:
            return try await executeShell(item, context: context)
        case .copyPath:
            return await MainActor.run {
                executeCopyPath(context)
            }
        case .createFile:
            return try await executeCreateFile(item, context: context)
        case .createFolder:
            return try await executeCreateFolder(item, context: context)
        case .openFinder:
            return try await executeOpenFinder(item, context: context)
        case .openApp:
            return try await executeOpenApp(item, context: context)
        case .bitwardenSearch:
            return try await executeBitwardenSearch(context: context)
        case .moveToTrash:
            return try await executeMoveToTrash(context: context)
        case .rename:
            return try await executeRename(context: context)
        case .cutFile:
            return executeCutFile(context: context)
        case .copyFile:
            return executeCopyFile(context: context)
        case .pasteFile:
            return try await executePasteFile(context: context)
        case .openWith:
            return try await executeOpenWith(context: context)
        case .shareFile:
            return try await executeShareFile(context: context)
        }
    }

    // MARK: - Shell 命令

    private func executeShell(_ item: CommandItem, context: ExecutionContext) async throws -> ExecutionResult {
        guard let command = item.command else {
            throw ExecutionError.missingCommand
        }

        if isInternalFileInfoCommand(command) {
            await MainActor.run {
                InternalFileInfoPresenter.shared.present(using: context)
            }
            return ExecutionResult(success: true, output: localized("executor.file_info_shown"))
        }

        if isInternalCopyPathCommand(item: item, command: command) {
            return await MainActor.run {
                executeCopyPath(context)
            }
        }

        // 处理旧版的带有 bug 的 AppleScript 终端启动代码，强制升级为原生更快的 open -a 指令
        var processedCommand = command
        if processedCommand.hasPrefix("osascript") {
            if processedCommand.contains("\"Terminal\"") && processedCommand.contains("cd") {
                processedCommand = "open -a Terminal '{dir}'"
            } else if processedCommand.contains("\"iTerm\"") && processedCommand.contains("cd") {
                processedCommand = "open -a iTerm '{dir}'"
            }
        }

        // 替换占位符
        let expandedCommand = expandCommand(processedCommand, context: context)

        // 是否在终端中执行
        if item.openInTerminal == true {
            return try await executeInTerminal(expandedCommand, directory: context.directory)
        } else {
            return try await executeSilently(expandedCommand)
        }
    }

    private func executeCopyPath(_ context: ExecutionContext) -> ExecutionResult {
        let paths: [String]
        if !context.selectedPaths.isEmpty {
            paths = context.selectedPaths
        } else if let filePath = context.filePath, !filePath.isEmpty {
            paths = [filePath]
        } else if !context.directory.isEmpty {
            paths = [context.directory]
        } else {
            return ExecutionResult(success: false, output: localized("executor.path_empty"))
        }

        let copiedText = paths.joined(separator: "\n")
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(copiedText, forType: .string)
        print("[CommandExecutor] 复制路径到剪贴板: \(copiedText)")
        return ExecutionResult(success: true, output: localized("executor.copied", with: copiedText))
    }

    func expandCommand(_ command: String, context: ExecutionContext) -> String {
        let effectivePath = (context.filePath?.isEmpty == false) ? context.filePath! : context.directory
        let effectiveFileName = context.fileName ?? URL(fileURLWithPath: effectivePath).lastPathComponent
        let replacements: [(token: String, value: String)] = [
            ("{path}", effectivePath),
            ("{dir}", context.directory),
            ("{filename}", effectiveFileName)
        ]

        enum QuoteState {
            case none
            case single
            case double
        }

        var quoteStack: [QuoteState] = [.none]
        var output = ""
        var index = command.startIndex

        while index < command.endIndex {
            let currentQuote = quoteStack.last ?? .none

            if let match = replacements.first(where: { command[index...].hasPrefix($0.token) }) {
                switch currentQuote {
                case .single:
                    output.append(escapeForSingleQuotedShell(match.value))
                case .double:
                    output.append(escapeForDoubleQuotedShell(match.value))
                case .none:
                    output.append("'\(escapeForSingleQuotedShell(match.value))'")
                }
                index = command.index(index, offsetBy: match.token.count)
                continue
            }

            let ch = command[index]

            if currentQuote == .single {
                output.append(ch)
                if ch == "'" {
                    quoteStack[quoteStack.count - 1] = .none
                }
                index = command.index(after: index)
                continue
            }

            if ch == "\\" {
                output.append(ch)
                let next = command.index(after: index)
                if next < command.endIndex {
                    output.append(command[next])
                    index = command.index(after: next)
                } else {
                    index = next
                }
                continue
            }

            if ch == "$", command[index...].hasPrefix("$(") {
                output.append("$(")
                quoteStack.append(.none)
                index = command.index(index, offsetBy: 2)
                continue
            }

            if ch == ")", currentQuote == .none, quoteStack.count > 1 {
                output.append(ch)
                quoteStack.removeLast()
                index = command.index(after: index)
                continue
            }

            if currentQuote == .double {
                output.append(ch)
                if ch == "\"" {
                    quoteStack[quoteStack.count - 1] = .none
                }
                index = command.index(after: index)
                continue
            }

            // currentQuote == .none
            output.append(ch)
            if ch == "'" {
                quoteStack[quoteStack.count - 1] = .single
            } else if ch == "\"" {
                quoteStack[quoteStack.count - 1] = .double
            }
            index = command.index(after: index)
        }

        return output
    }

    private func escapeForSingleQuotedShell(_ value: String) -> String {
        value.replacingOccurrences(of: "'", with: "'\\''")
    }

    private func escapeForDoubleQuotedShell(_ value: String) -> String {
        var escaped = value
        escaped = escaped.replacingOccurrences(of: "\\", with: "\\\\")
        escaped = escaped.replacingOccurrences(of: "\"", with: "\\\"")
        escaped = escaped.replacingOccurrences(of: "$", with: "\\$")
        escaped = escaped.replacingOccurrences(of: "`", with: "\\`")
        return escaped
    }

    private func executeSilently(_ command: String) async throws -> ExecutionResult {
        print("[CommandExecutor] executeSilently: \(command)")

        // 对于其他命令（包括 osascript 直接调用 Terminal/iTerm），使用 zsh 执行
        print("[CommandExecutor] Using zsh to execute")
        return try await withCheckedThrowingContinuation { continuation in
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/zsh")
            task.arguments = ["-c", command]
            task.environment = {
                var env = ProcessInfo.processInfo.environment
                env["LANG"] = "en_US.UTF-8"
                return env
            }()

            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = pipe

            do {
                try task.run()
                task.waitUntilExit()

                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let output = String(data: data, encoding: .utf8) ?? ""
                print("[CommandExecutor] zsh output: \(output), status: \(task.terminationStatus)")

                if task.terminationStatus == 0 {
                    continuation.resume(returning: ExecutionResult(success: true, output: output))
                } else {
                    continuation.resume(throwing: ExecutionError.commandFailed(output))
                }
            } catch {
                print("[CommandExecutor] zsh error: \(error)")
                continuation.resume(throwing: ExecutionError.executionFailed(error.localizedDescription))
            }
        }
    }

    private func executeInTerminal(_ command: String, directory: String) async throws -> ExecutionResult {
        // 命令已经通过 expandCommand 替换了 {dir}，直接使用
        let script = command

        // 安全转义 AppleScript 中的字符串（处理反斜杠和双引号）
        let appleScriptEscapedScript = script
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")

        let appleScript = """
        tell application "Terminal"
            activate
            do script "\(appleScriptEscapedScript)"
        end tell
        """

        var error: NSDictionary?
        if let scriptObject = NSAppleScript(source: appleScript) {
            scriptObject.executeAndReturnError(&error)

            if let error = error {
                throw ExecutionError.executionFailed(error.description)
            }
        }

        return ExecutionResult(success: true, output: localized("executor.terminal_executed"))
    }

    // MARK: - 新建文件

    private func executeCreateFile(_ item: CommandItem, context: ExecutionContext) async throws -> ExecutionResult {
        guard let template = item.template,
              let ext = item.fileExtension else {
            throw ExecutionError.missingTemplate
        }

        // 解析文件名 - 使用用户输入
        let fileName = await withCheckedContinuation { continuation in
            UserInputHelper.promptFileName(extension: ext, directory: context.directory) { name in
                continuation.resume(returning: name)
            }
        }

        // 用户取消
        guard let fileName = fileName else {
            return ExecutionResult(success: false, output: localized("executor.cancelled"))
        }

        let fullFileName = "\(fileName).\(ext)"
        let fileURL = URL(fileURLWithPath: context.directory).appendingPathComponent(fullFileName)

        // 检查文件是否已存在
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let shouldReplace = await withCheckedContinuation { continuation in
                DispatchQueue.main.async {
                    let alert = NSAlert()
                    alert.messageText = localized("input.file_exists.title")
                    alert.informativeText = localized("input.file_exists.message", with: fullFileName)
                    alert.addButton(withTitle: localized("input.file_exists.replace"))
                    alert.addButton(withTitle: localized("common.cancel"))

                    let tempWindow = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
                    tempWindow.level = .floating
                    let mouseLocation = NSEvent.mouseLocation
                    tempWindow.setFrame(NSRect(origin: NSPoint(x: mouseLocation.x - 320, y: mouseLocation.y - 20), size: NSSize(width: 320, height: 140)), display: true)
                    tempWindow.makeKeyAndOrderFront(nil)

                    alert.beginSheetModal(for: tempWindow) { response in
                        tempWindow.orderOut(nil)
                        continuation.resume(returning: response == .alertFirstButtonReturn)
                    }
                }
            }

            if !shouldReplace {
                return ExecutionResult(success: false, output: localized("executor.cancelled"))
            }
        }

        // 渲染模板
        let content = renderTemplate(template, fileName: fileName)

        do {
            try content.write(to: fileURL, atomically: true, encoding: .utf8)

            selectInFinder(fileURL, directory: context.directory)

            let createdName = fileURL.lastPathComponent
            return ExecutionResult(success: true, output: localized("executor.created", with: createdName))
        } catch {
            throw ExecutionError.executionFailed(error.localizedDescription)
        }
    }

    private func renderTemplate(_ template: String, fileName: String) -> String {
        let now = Date()
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short

        return template
            .replacingOccurrences(of: "{{FILENAME}}", with: fileName)
            .replacingOccurrences(of: "{{DATE}}", with: formatter.string(from: now))
            .replacingOccurrences(of: "{{TIME}}", with: formatter.string(from: now))
    }

    /// 在 Finder 中选中指定文件/文件夹（不弹新窗口）
    private func selectInFinder(_ url: URL, directory: String) {
        // 桌面上不激活 Finder，避免弹出窗口
        let desktop = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop").path
        if directory == desktop { return }

        let script = """
        tell application "Finder"
            try
                activate
                select (POSIX file "\(url.path)" as alias)
            end try
        end tell
        """
        var error: NSDictionary?
        if let appleScript = NSAppleScript(source: script) {
            appleScript.executeAndReturnError(&error)
        }
    }

    // MARK: - 新建文件夹

    private func executeCreateFolder(_ item: CommandItem, context: ExecutionContext) async throws -> ExecutionResult {
        // 使用用户输入的文件夹名
        let folderName = await withCheckedContinuation { continuation in
            UserInputHelper.promptFolderName(directory: context.directory) { name in
                continuation.resume(returning: name)
            }
        }

        // 用户取消
        guard let folderName = folderName else {
            return ExecutionResult(success: false, output: localized("executor.cancelled"))
        }

        let folderURL = URL(fileURLWithPath: context.directory).appendingPathComponent(folderName)

        // 检查文件夹是否已存在
        if FileManager.default.fileExists(atPath: folderURL.path) {
            let shouldReplace = await withCheckedContinuation { continuation in
                DispatchQueue.main.async {
                    let alert = NSAlert()
                    alert.messageText = localized("input.folder_exists.title")
                    alert.informativeText = localized("input.folder_exists.message", with: folderName)
                    alert.addButton(withTitle: localized("input.file_exists.replace"))
                    alert.addButton(withTitle: localized("common.cancel"))

                    let tempWindow = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
                    tempWindow.level = .floating
                    let mouseLocation = NSEvent.mouseLocation
                    tempWindow.setFrame(NSRect(origin: NSPoint(x: mouseLocation.x - 320, y: mouseLocation.y - 20), size: NSSize(width: 320, height: 140)), display: true)
                    tempWindow.makeKeyAndOrderFront(nil)

                    alert.beginSheetModal(for: tempWindow) { response in
                        tempWindow.orderOut(nil)
                        continuation.resume(returning: response == .alertFirstButtonReturn)
                    }
                }
            }

            if !shouldReplace {
                return ExecutionResult(success: false, output: localized("executor.cancelled"))
            }

            // 删除已存在的文件夹
            try FileManager.default.removeItem(at: folderURL)
        }

        do {
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)

            selectInFinder(folderURL, directory: context.directory)

            let createdName = folderURL.lastPathComponent
            return ExecutionResult(success: true, output: localized("executor.created", with: createdName))
        } catch {
            throw ExecutionError.executionFailed(error.localizedDescription)
        }
    }

    // MARK: - 打开目录

    private func executeOpenFinder(_ item: CommandItem, context: ExecutionContext) async throws -> ExecutionResult {
        let path: String
        if let target = item.targetPath {
            // 处理 ~ 路径
            path = (target as NSString).expandingTildeInPath
        } else {
            path = context.directory
        }

        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.open(url)

        return ExecutionResult(success: true, output: localized("executor.opened_in_finder", with: path))
    }

    // MARK: - 打开应用

    private func executeOpenApp(_ item: CommandItem, context: ExecutionContext) async throws -> ExecutionResult {
        guard let path = item.targetPath else {
            throw ExecutionError.missingPath
        }

        let url = URL(fileURLWithPath: path)

        try await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())

        return ExecutionResult(success: true, output: localized("executor.app_opened"))
    }

    // MARK: - Bitwarden 密码搜索

    private func executeBitwardenSearch(context: ExecutionContext) async throws -> ExecutionResult {
        // 弹出搜索框获取用户输入
        let query = await withCheckedContinuation { continuation in
            UserInputHelper.promptBitwardenSearch { searchText in
                continuation.resume(returning: searchText ?? "")
            }
        }

        guard !query.isEmpty else {
            return ExecutionResult(success: false, output: localized("executor.search_cancelled"))
        }

        // 搜索密码
        let items = try await BitwardenService.shared.searchPasswords(query: query)

        if items.isEmpty {
            return ExecutionResult(success: true, output: localized("executor.no_matching_passwords"))
        }

        // 如果只有一个结果，直接复制
        if items.count == 1, let item = items.first, let login = item.login, let password = login.password {
            copyToClipboard(password)
            return ExecutionResult(success: true, output: localized("executor.copied_password", with: item.name))
        }

        // 多个结果，弹出选择
        let selectedItem = await withCheckedContinuation { continuation in
            UserInputHelper.showBitwardenResults(items: items) { selected in
                continuation.resume(returning: selected)
            }
        }

        if let item = selectedItem, let login = item.login, let password = login.password {
            copyToClipboard(password)
            return ExecutionResult(success: true, output: localized("executor.copied_password", with: item.name))
        }

        return ExecutionResult(success: false, output: localized("executor.not_selected"))
    }

    private func copyToClipboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    // MARK: - 移到废纸篓

    private func executeMoveToTrash(context: ExecutionContext) async throws -> ExecutionResult {
        guard let filePath = context.filePath else {
            throw ExecutionError.missingCommand
        }
        let url = URL(fileURLWithPath: filePath)

        // 确认弹窗
        let confirmed = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.messageText = localized("command.move_to_trash.confirm_title")
                alert.informativeText = localized("command.move_to_trash.confirm_message", with: url.lastPathComponent)
                alert.alertStyle = .warning
                alert.addButton(withTitle: localized("common.delete"))
                alert.addButton(withTitle: localized("common.cancel"))

                let tempWindow = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
                tempWindow.level = .floating
                let mouseLocation = NSEvent.mouseLocation
                tempWindow.setFrame(NSRect(origin: NSPoint(x: mouseLocation.x - 160, y: mouseLocation.y - 20), size: NSSize(width: 320, height: 140)), display: true)
                tempWindow.makeKeyAndOrderFront(nil)

                alert.beginSheetModal(for: tempWindow) { response in
                    tempWindow.orderOut(nil)
                    continuation.resume(returning: response == .alertFirstButtonReturn)
                }
            }
        }

        guard confirmed else {
            return ExecutionResult(success: false, output: localized("common.cancel"))
        }

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ExecutionResult, Error>) in
            DispatchQueue.main.async {
                do {
                    try NSWorkspace.shared.recycle([url])
                    continuation.resume(returning: ExecutionResult(success: true, output: localized("command.move_to_trash.success", with: url.lastPathComponent)))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - 重命名

    private func executeRename(context: ExecutionContext) async throws -> ExecutionResult {
        guard let filePath = context.filePath else {
            throw ExecutionError.missingCommand
        }
        let url = URL(fileURLWithPath: filePath)
        let currentName = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension

        let newName = await UserInputHelper.promptRename(currentName: currentName)

        guard let newName = newName, !newName.isEmpty else {
            return ExecutionResult(success: false, output: localized("common.cancel"))
        }

        let newFileName = ext.isEmpty ? newName : "\(newName).\(ext)"
        let newURL = url.deletingLastPathComponent().appendingPathComponent(newFileName)

        do {
            try FileManager.default.moveItem(at: url, to: newURL)
            return ExecutionResult(success: true, output: localized("command.rename.success", with: newFileName))
        } catch {
            throw error
        }
    }

    // MARK: - 剪切

    private func executeCutFile(context: ExecutionContext) -> ExecutionResult {
        guard let filePath = context.filePath else {
            return ExecutionResult(success: false, output: localized("command.cut.no_file"))
        }
        ClipboardService.shared.setCut(path: filePath)
        return ExecutionResult(success: true, output: localized("command.cut.success", with: URL(fileURLWithPath: filePath).lastPathComponent))
    }

    // MARK: - 复制文件

    private func executeCopyFile(context: ExecutionContext) -> ExecutionResult {
        guard let filePath = context.filePath else {
            return ExecutionResult(success: false, output: localized("command.copy.no_file"))
        }
        ClipboardService.shared.setCopy(path: filePath)
        return ExecutionResult(success: true, output: localized("command.copy.success", with: URL(fileURLWithPath: filePath).lastPathComponent))
    }

    // MARK: - 粘贴

    private func executePasteFile(context: ExecutionContext) async throws -> ExecutionResult {
        guard let sourcePath = ClipboardService.shared.sourcePath,
              let operation = ClipboardService.shared.operation else {
            return ExecutionResult(success: false, output: localized("command.paste.empty"))
        }

        let sourceURL = URL(fileURLWithPath: sourcePath)
        let destDir = context.directory
        let destURL = URL(fileURLWithPath: destDir).appendingPathComponent(sourceURL.lastPathComponent)

        do {
            switch operation {
            case .cut:
                try FileManager.default.moveItem(at: sourceURL, to: destURL)
                ClipboardService.shared.clear()
                return ExecutionResult(success: true, output: localized("command.paste.moved", with: sourceURL.lastPathComponent))
            case .copy:
                try FileManager.default.copyItem(at: sourceURL, to: destURL)
                ClipboardService.shared.clear()
                return ExecutionResult(success: true, output: localized("command.paste.copied", with: sourceURL.lastPathComponent))
            }
        } catch {
            throw error
        }
    }

    // MARK: - 用其他程序打开

    private func executeOpenWith(context: ExecutionContext) async throws -> ExecutionResult {
        guard let filePath = context.filePath else {
            throw ExecutionError.missingCommand
        }

        let appURL = await withCheckedContinuation { (continuation: CheckedContinuation<URL?, Never>) in
            DispatchQueue.main.async {
                let panel = NSOpenPanel()
                panel.title = localized("command.open_with.title")
                panel.message = localized("command.open_with.message")
                panel.canChooseFiles = true
                panel.canChooseDirectories = false
                panel.allowsMultipleSelection = false
                panel.directoryURL = URL(fileURLWithPath: "/Applications")
                panel.allowedContentTypes = [.application]

                NSApp.activate(ignoringOtherApps: true)
                let result = panel.runModal()
                continuation.resume(returning: result == .OK ? panel.url : nil)
            }
        }

        guard let appURL = appURL else {
            return ExecutionResult(success: false, output: localized("common.cancel"))
        }

        let fileURL = URL(fileURLWithPath: filePath)
        try await NSWorkspace.shared.open([fileURL], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
        return ExecutionResult(success: true, output: localized("command.open_with.success", with: appURL.deletingPathExtension().lastPathComponent))
    }

    // MARK: - 共享

    private func executeShareFile(context: ExecutionContext) async throws -> ExecutionResult {
        guard let filePath = context.filePath else {
            throw ExecutionError.missingCommand
        }

        let url = URL(fileURLWithPath: filePath)

        return await withCheckedContinuation { (continuation: CheckedContinuation<ExecutionResult, Never>) in
            DispatchQueue.main.async {
                // 创建临时窗口作为 picker 的锚点
                let mouseLocation = NSEvent.mouseLocation
                let anchorView = NSView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
                let tempWindow = NSWindow(contentRect: NSRect(origin: mouseLocation, size: NSSize(width: 1, height: 1)),
                                          styleMask: .borderless, backing: .buffered, defer: false)
                tempWindow.level = .floating
                tempWindow.contentView = anchorView
                tempWindow.orderFront(nil)

                let picker = NSSharingServicePicker(items: [url])
                picker.delegate = SharePickerDelegate.shared
                SharePickerDelegate.shared.onDismiss = {
                    tempWindow.orderOut(nil)
                    continuation.resume(returning: ExecutionResult(success: true, output: localized("command.share.shown")))
                }
                picker.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .minY)
            }
        }
    }
}

// MARK: - 共享 Picker 代理

private class SharePickerDelegate: NSObject, NSSharingServicePickerDelegate {
    static let shared = SharePickerDelegate()
    var onDismiss: (() -> Void)?

    func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        onDismiss?()
        onDismiss = nil
    }

    func sharingServicePickerDidDismiss(_ sharingServicePicker: NSSharingServicePicker) {
        onDismiss?()
        onDismiss = nil
    }
}

// MARK: - 内置文件信息

private func isInternalFileInfoCommand(_ command: String) -> Bool {
    command == InternalShellCommand.fileInfo || command.contains("/usr/local/bin/getinfo")
}

private func isInternalCopyPathCommand(item: CommandItem, command: String) -> Bool {
    let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed == InternalShellCommand.copyPath {
        return true
    }
    if trimmed == "echo -n '{path}' | pbcopy" || trimmed == "printf '%s' '{path}' | pbcopy" {
        return true
    }
    return item.name == "shell.copy_path" && trimmed.contains("pbcopy")
}

private struct FileInfoRecord: Identifiable {
    let id = UUID()
    let url: URL
    let icon: NSImage
    let name: String
    let path: String
    let type: String
    let size: String
    let created: String
    let modified: String
    let permissions: String
    let details: [String]

    init(url: URL) {
        self.url = url

        let fileManager = FileManager.default
        let path = url.path
        self.path = path
        self.name = url.lastPathComponent

        let icon = NSWorkspace.shared.icon(forFile: path)
        icon.size = NSSize(width: 34, height: 34)
        self.icon = icon

        let attrs = (try? fileManager.attributesOfItem(atPath: path)) ?? [:]
        let isDirectory = (attrs[.type] as? FileAttributeType) == .typeDirectory

        if isDirectory {
            self.type = localized("command_type.folder")
        } else if let utType = UTType(filenameExtension: url.pathExtension) {
            self.type = utType.localizedDescription ?? ".\(url.pathExtension)"
        } else if !url.pathExtension.isEmpty {
            self.type = ".\(url.pathExtension)"
        } else {
            self.type = localized("command_type.file")
        }

        let rawSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        self.size = isDirectory ? FileInfoFormatter.folderSize(at: url) : FileInfoFormatter.formatSize(rawSize)
        self.created = FileInfoFormatter.formatDate(attrs[.creationDate] as? Date)
        self.modified = FileInfoFormatter.formatDate(attrs[.modificationDate] as? Date)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
        self.permissions = String(perms, radix: 8)

        var extraDetails: [String] = []
        if isDirectory {
            extraDetails.append(localized("file_info.items", with: "\(FileInfoFormatter.folderItemCount(at: url))"))
        }
        if let dimensions = FileInfoFormatter.imageDimensions(at: url) {
            extraDetails.append(dimensions)
        }
        self.details = extraDetails
    }
}

private enum FileInfoFormatter {
    static func formatSize(_ size: Int64) -> String {
        if size < 1024 { return "\(size) B" }
        if size < 1024 * 1024 { return String(format: "%.1f KB", Double(size) / 1024.0) }
        if size < 1024 * 1024 * 1024 { return String(format: "%.1f MB", Double(size) / (1024.0 * 1024.0)) }
        return String(format: "%.2f GB", Double(size) / (1024.0 * 1024.0 * 1024.0))
    }

    static func formatDate(_ date: Date?) -> String {
        guard let date else { return "—" }
        let formatter = DateFormatter()
        formatter.locale = Locale.current
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    static func folderItemCount(at url: URL) -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: url.path).count) ?? 0
    }

    static func folderSize(at url: URL) -> String {
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else {
            return "0 B"
        }

        var totalSize: Int64 = 0
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if values?.isRegularFile == true {
                totalSize += Int64(values?.fileSize ?? 0)
            }
        }
        return formatSize(totalSize)
    }

    static func imageDimensions(at url: URL) -> String? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let height = properties[kCGImagePropertyPixelHeight as String] as? Int else {
            return nil
        }
        return "\(width) × \(height) px"
    }
}

private struct FileInfoPanelView: View {
    let records: [FileInfoRecord]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(records) { record in
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .center, spacing: 10) {
                            Image(nsImage: record.icon)
                                .resizable()
                                .frame(width: 34, height: 34)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(record.name)
                                    .font(.system(size: 15, weight: .semibold))
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                Text(record.path)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }

                        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                            FileInfoGridRow(label: localized("file_info.type"), value: record.type)
                            FileInfoGridRow(label: localized("file_info.size"), value: record.size)
                            FileInfoGridRow(label: localized("file_info.created"), value: record.created)
                            FileInfoGridRow(label: localized("file_info.modified"), value: record.modified)
                            FileInfoGridRow(label: localized("file_info.permissions"), value: record.permissions)
                            ForEach(record.details, id: \.self) { detail in
                                FileInfoGridRow(label: localized("file_info.extra"), value: detail)
                            }
                        }
                    }
                    .padding(14)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(.ultraThinMaterial)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(Color.white.opacity(0.14), lineWidth: 1)
                    )
                }
            }
            .padding(16)
        }
        .frame(width: 520, height: min(560, max(240, CGFloat(records.count) * 180)))
        .background(Color.clear)
    }
}

private struct FileInfoGridRow: View {
    let label: String
    let value: String

    var body: some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 80, alignment: .leading)

            Text(value)
                .font(.system(size: 11))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

@MainActor
private final class InternalFileInfoPresenter {
    static let shared = InternalFileInfoPresenter()

    private var panel: NSPanel?
    private var dismissMonitor: Any?

    func dismiss() {
        if let monitor = dismissMonitor {
            NSEvent.removeMonitor(monitor)
            dismissMonitor = nil
        }
        panel?.orderOut(nil)
        panel = nil
    }

    private func startDismissMonitor() {
        stopDismissMonitor()
        dismissMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] _ in
            guard let self = self, self.panel?.isVisible == true else { return }
            DispatchQueue.main.async {
                self.dismiss()
            }
        }
    }

    private func stopDismissMonitor() {
        if let monitor = dismissMonitor {
            NSEvent.removeMonitor(monitor)
            dismissMonitor = nil
        }
    }

    func present(using context: ExecutionContext) {
        let selection = AppDelegate.shared?.getSavedFinderSelection() ?? []
        let urls = selection.isEmpty ? fallbackURLs(from: context) : selection
        let records = urls.compactMap { FileInfoRecord(url: $0) }

        guard !records.isEmpty else { return }

        let hostingController = NSHostingController(rootView: FileInfoPanelView(records: records))
        let panelSize = panelSize(for: records.count)
        let frame = frameForPanel(size: panelSize)
        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.titled, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.contentViewController = hostingController
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true

        if let existing = self.panel {
            existing.orderOut(nil)
        }
        self.panel = panel

        panel.makeKeyAndOrderFront(nil)
        startDismissMonitor()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func panelSize(for recordCount: Int) -> NSSize {
        let height = min(560, max(240, CGFloat(recordCount) * 180))
        return NSSize(width: 520, height: height)
    }

    private func frameForPanel(size: NSSize) -> NSRect {
        let mouseLocation = NSEvent.mouseLocation
        let screen = screen(at: mouseLocation) ?? NSScreen.main
        guard let screen else {
            return NSRect(x: mouseLocation.x, y: mouseLocation.y - size.height, width: size.width, height: size.height)
        }

        let screenFrame = screen.visibleFrame
        var origin = NSPoint(
            x: mouseLocation.x,
            y: mouseLocation.y - size.height
        )

        if origin.x + size.width > screenFrame.maxX {
            origin.x = screenFrame.maxX - size.width
        }
        if origin.x < screenFrame.minX {
            origin.x = screenFrame.minX
        }
        if origin.y < screenFrame.minY {
            origin.y = screenFrame.minY
        }
        if origin.y + size.height > screenFrame.maxY {
            origin.y = screenFrame.maxY - size.height
        }

        return NSRect(origin: origin, size: size)
    }

    private func screen(at location: NSPoint) -> NSScreen? {
        NSScreen.screens.first { screen in
            NSMouseInRect(location, screen.frame, false)
        }
    }

    private func fallbackURLs(from context: ExecutionContext) -> [URL] {
        if let filePath = context.filePath, !filePath.isEmpty {
            return [URL(fileURLWithPath: filePath)]
        }

        if !context.directory.isEmpty {
            return [URL(fileURLWithPath: context.directory)]
        }

        return []
    }
}

// MARK: - 轻量执行反馈 HUD

@MainActor
final class ActionFeedbackHUD {
    static let shared = ActionFeedbackHUD()

    private var panel: NSPanel?
    private var dismissWorkItem: DispatchWorkItem?

    private init() {}

    func show(message: String, isError: Bool = false) {
        dismissWorkItem?.cancel()

        let hudView = ActionFeedbackHUDView(message: message, isError: isError)
        let hostingController = NSHostingController(rootView: hudView)
        let fittingSize = hostingController.view.fittingSize
        let width = min(max(fittingSize.width, 160), 380)
        let height = max(fittingSize.height, 36)

        let mouseLocation = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)

        let origin = NSPoint(
            x: visibleFrame.midX - width / 2,
            y: visibleFrame.minY + 72
        )

        let hudPanel: NSPanel
        if let existing = panel {
            hudPanel = existing
            hudPanel.contentViewController = hostingController
            hudPanel.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: true)
        } else {
            let newPanel = NSPanel(
                contentRect: NSRect(origin: origin, size: NSSize(width: width, height: height)),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            newPanel.contentViewController = hostingController
            newPanel.isFloatingPanel = true
            newPanel.level = .statusBar
            newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            newPanel.backgroundColor = .clear
            newPanel.isOpaque = false
            newPanel.hasShadow = true
            newPanel.ignoresMouseEvents = true
            newPanel.hidesOnDeactivate = false
            panel = newPanel
            hudPanel = newPanel
        }

        hudPanel.alphaValue = 0
        hudPanel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.14
            hudPanel.animator().alphaValue = 1
        }

        let workItem = DispatchWorkItem { [weak self] in
            guard let self, let hudPanel = self.panel else { return }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.22
                hudPanel.animator().alphaValue = 0
            }, completionHandler: {
                hudPanel.orderOut(nil)
            })
        }
        dismissWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + (isError ? 2.0 : 1.15), execute: workItem)
    }
}

private struct ActionFeedbackHUDView: View {
    let message: String
    let isError: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isError ? "xmark.circle.fill" : "checkmark.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(isError ? Color.red : Color.green)

            Text(message)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(
            Capsule(style: .continuous)
                .fill(.regularMaterial)
        )
        .overlay(
            Capsule(style: .continuous)
                .stroke(Color.primary.opacity(0.10), lineWidth: 1)
        )
    }
}
