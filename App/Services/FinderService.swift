import Foundation
import AppKit
import ApplicationServices

enum FinderAutomationPermissionStatus: Equatable {
    case granted
    case denied
    case notDetermined
    case targetNotRunning
    case unknown(OSStatus)
}

/// Finder 交互服务 - 获取当前选中的文件/目录
class FinderService: FinderServiceProtocol {
    static let shared = FinderService()

    private(set) var lastErrorWasPermissionDenied = false
    var onAutomationPermissionDenied: (() -> Void)?

    private init() {}

    /// 检查对 Finder 的自动化（Apple Events）权限状态
    func automationPermissionStatus(askUserIfNeeded: Bool = false) -> FinderAutomationPermissionStatus {
        let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.finder")
        let status = AEDeterminePermissionToAutomateTarget(
            target.aeDesc,
            typeWildCard,
            typeWildCard,
            askUserIfNeeded
        )
        switch status {
        case noErr:
            return .granted
        case OSStatus(errAEEventNotPermitted):
            return .denied
        case OSStatus(errAEEventWouldRequireUserConsent):
            return .notDetermined
        case OSStatus(procNotFound):
            return .targetNotRunning
        default:
            return .unknown(status)
        }
    }

    /// 获取当前 Finder 选中的文件和目录（无选中项时返回当前 Finder 窗口目录）
    func getSelectedItems() -> [URL] {
        // 注意：不要吞掉 -1743（errAEEventNotPermitted），让 Swift 层感知权限拒绝
        let script = """
        tell application "Finder"
            set sel to selection
            if sel is not {} then
                set pathList to ""
                repeat with i from 1 to (count sel)
                    try
                        set anItem to item i of sel
                        set pathList to pathList & POSIX path of (anItem as alias) & linefeed
                    on error errMsg number errNum
                        if errNum is -1743 then error errMsg number errNum
                    end try
                end repeat
                return pathList
            else if (count of Finder windows) > 0 then
                try
                    return POSIX path of (target of front Finder window as alias)
                on error errMsg number errNum
                    if errNum is -1743 then error errMsg number errNum
                    return ""
                end try
            else
                return ""
            end if
        end tell
        """

        return executeAppleScript(script: script)
    }

    /// 仅获取当前 Finder 明确选中的项目（无选中项时返回空数组，不回退到窗口路径）
    func getExplicitSelection() -> [URL] {
        let script = """
        tell application "Finder"
            set sel to selection
            if sel is not {} then
                set pathList to ""
                repeat with i from 1 to (count sel)
                    try
                        set anItem to item i of sel
                        set pathList to pathList & POSIX path of (anItem as alias) & linefeed
                    on error errMsg number errNum
                        if errNum is -1743 then error errMsg number errNum
                    end try
                end repeat
                return pathList
            else
                return ""
            end if
        end tell
        """

        return executeAppleScript(script: script)
    }

    /// 执行 AppleScript 并解析结果
    private func executeAppleScript(script: String) -> [URL] {
        lastErrorWasPermissionDenied = false
        var error: NSDictionary?
        guard let appleScript = NSAppleScript(source: script) else {
            print("[FinderService] NSAppleScript 创建失败")
            return []
        }

        let result = appleScript.executeAndReturnError(&error)

        if let error = error {
            handleAppleScriptError(error, context: "executeAppleScript")
            return []
        }

        let paths = parsePaths(from: result)

        print("[FinderService] 解析后路径数量: \(paths.count)")
        return paths
    }

    private func handleAppleScriptError(_ error: NSDictionary, context: String) {
        print("[FinderService] \(context) AppleScript 错误: \(error)")
        if let errorNumber = error[NSAppleScript.errorNumber] as? Int,
           errorNumber == Int(errAEEventNotPermitted) {
            lastErrorWasPermissionDenied = true
            DispatchQueue.main.async { [weak self] in
                self?.onAutomationPermissionDenied?()
            }
        }
    }

    private func parsePaths(from result: NSAppleEventDescriptor) -> [URL] {
        if result.numberOfItems > 0 {
            var paths: [URL] = []
            for index in 1...result.numberOfItems {
                guard let descriptor = result.atIndex(index),
                      let path = descriptor.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !path.isEmpty else {
                    continue
                }
                paths.append(URL(fileURLWithPath: path))
            }

            if !paths.isEmpty {
                print("[FinderService] 获取到路径列表: \(paths.map { $0.path })")
                return paths
            }
        }

        guard let pathString = result.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !pathString.isEmpty else {
            print("[FinderService] AppleScript 返回空值")
            return []
        }

        print("[FinderService] 获取到路径文本: \(pathString)")

        return pathString.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { URL(fileURLWithPath: $0) }
    }

    /// 获取当前目录
    func getCurrentDirectory() -> String {
        let items = getSelectedItems()
        print("[FinderService] getCurrentDirectory: items count = \(items.count)")

        if let firstItem = items.first {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: firstItem.path, isDirectory: &isDirectory) {
                if isDirectory.boolValue {
                    print("[FinderService] 选中的是文件夹: \(firstItem.path)")
                    return firstItem.path
                } else {
                    let dir = firstItem.deletingLastPathComponent().path
                    print("[FinderService] 选中的是文件,所在目录: \(dir)")
                    return dir
                }
            }
        }

        // 如果没有选中，返回当前 Finder 窗口路径
        if let finderDir = getFrontFinderWindowDirectory(), !finderDir.isEmpty {
            print("[FinderService] 无选中项，使用 Finder 窗口路径: \(finderDir)")
            return finderDir
        }

        // 如果还是失败，返回桌面
        let desktop = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop")
            .path
        print("[FinderService] 全部失败，返回桌面: \(desktop)")
        return desktop
    }

    /// 获取当前 Finder 窗口的路径
    func getFrontFinderWindowDirectory() -> String? {
        lastErrorWasPermissionDenied = false
        let script = """
        tell application "Finder"
            if (count of Finder windows) > 0 then
                try
                    return POSIX path of (target of front Finder window as alias)
                on error errMsg number errNum
                    if errNum is -1743 then error errMsg number errNum
                    return ""
                end try
            else
                return ""
            end if
        end tell
        """

        var error: NSDictionary?
        guard let appleScript = NSAppleScript(source: script) else {
            print("[FinderService] getFrontFinderWindowDirectory NSAppleScript 创建失败")
            return nil
        }

        let result = appleScript.executeAndReturnError(&error)
        if let error = error {
            handleAppleScriptError(error, context: "getFrontFinderWindowDirectory")
            return nil
        }
        let rawPath = result.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let rawPath, !rawPath.isEmpty else {
            return nil
        }
        let normalized = URL(fileURLWithPath: rawPath).path
        print("[FinderService] getFrontFinderWindowDirectory 返回: \(normalized)")
        return normalized
    }

    /// 检查当前 Finder 窗口是否在废纸篓目录
    func isFinderInTrash() -> Bool {
        let script = """
        tell application "Finder"
            if (count of Finder windows) > 0 then
                try
                    set currentTarget to target of front Finder window
                    return (POSIX path of (currentTarget as alias)) contains "/.Trash"
                on error
                    return false
                end try
            else
                return false
            end if
        end tell
        """

        var error: NSDictionary?
        guard let appleScript = NSAppleScript(source: script) else { return false }
        let result = appleScript.executeAndReturnError(&error)
        if error != nil {
            return false
        }
        return result.booleanValue
    }

    /// 获取选中的第一个文件/目录的路径
    func getFirstSelectedPath() -> String? {
        return getSelectedItems().first?.path
    }
}
