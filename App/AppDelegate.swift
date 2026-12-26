import AppKit
import ApplicationServices
import OSLog
import SwiftUI

private final class SearchPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

fileprivate func rightClickEventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else {
        return Unmanaged.passUnretained(event)
    }

    let appDelegate = Unmanaged<AppDelegate>.fromOpaque(userInfo).takeUnretainedValue()

    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let eventTap = appDelegate.rightClickEventTap {
            CGEvent.tapEnable(tap: eventTap, enable: true)
        }
        return Unmanaged.passUnretained(event)
    }

    guard type == .rightMouseDown else {
        return Unmanaged.passUnretained(event)
    }

    if !appDelegate.shouldOpenQuickHubForRightClick(with: event.flags) {
        return Unmanaged.passUnretained(event)
    }

    guard let target = appDelegate.evaluateRightClickTarget(at: event.location) else {
        return Unmanaged.passUnretained(event)
    }

    DispatchQueue.main.async {
        appDelegate.handleInterceptedRightClick(target: target)
    }

    return nil
}

class AppDelegate: NSObject, NSApplicationDelegate {
    private let logger = Logger(subsystem: "com.quickhub.app", category: "RightClick")

    private enum PanelInvocationSource {
        case menuBar
        case hotkey
        case rightClick

        var showsFooterActions: Bool {
            switch self {
            case .menuBar:
                return true
            case .hotkey, .rightClick:
                return false
            }
        }
    }

    static var shared: AppDelegate? {
        return NSApp.delegate as? AppDelegate
    }

    private var statusItem: NSStatusItem?
    private var panel: NSPanel!
    private var settingsWindow: NSWindow?
    private var settingsKeyMonitor: Any?
    private var eventMonitor: Any?
    private var settingsHostingController: NSHostingController<AppSettingsView>?
    private var globalHotkeyMonitor: Any?
    private var panelDismissMonitor: Any?
    private var debugMonitor: Any?
    private var languageObserver: NSObjectProtocol?
    private var appActivationObserver: NSObjectProtocol?
    fileprivate var rightClickEventTap: CFMachPort?
    private var rightClickRunLoopSource: CFRunLoopSource?
    private var welcomeWindow: NSWindow?
    fileprivate struct RightClickTarget {
        let clickedOnDesktop: Bool
        let itemURL: URL?
        let windowDirectoryURL: URL?
    }

    private var accessibilityAlertShown = false
    private var accessibilityPromptPresentedThisLaunch = false
    private var automationAlertShownThisLaunch = false
    private var lastAccessibilityTrustedState = false
    // 保存当前 Finder 选中项与上下文，在面板打开时获取
    private var currentFinderSelection: [URL] = []
    private(set) var targetIsDesktop = false
    private var rightClickedItemURL: URL?
    private var rightClickedWindowDirectory: String?

    // 提供给外部访问保存的 Finder 选择
    func getSavedFinderSelection() -> [URL] {
        return currentFinderSelection
    }

    struct PanelContextSummary {
        let icon: String
        let label: String
        let detail: String?
    }

    func currentContextSummary() -> PanelContextSummary {
        let context = buildExecutionContext()

        if targetIsDesktop && context.selectedPaths.isEmpty {
            return PanelContextSummary(
                icon: "desktopcomputer",
                label: localized("popover.context.desktop"),
                detail: nil
            )
        }

        if context.selectedPaths.count > 1 {
            let parentName = URL(fileURLWithPath: context.directory).lastPathComponent
            return PanelContextSummary(
                icon: "doc.on.doc.fill",
                label: localized("popover.context.multiple_items", with: "\(context.selectedPaths.count)"),
                detail: parentName.isEmpty ? nil : parentName
            )
        }

        if let filePath = context.filePath, !filePath.isEmpty {
            let url = URL(fileURLWithPath: filePath)
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: filePath, isDirectory: &isDir)
            let isDirectory = exists && isDir.boolValue
            let parentName = url.deletingLastPathComponent().lastPathComponent
            return PanelContextSummary(
                icon: isDirectory ? "folder.fill" : "doc.fill",
                label: url.lastPathComponent,
                detail: isDirectory ? nil : (parentName.isEmpty ? nil : parentName)
            )
        }

        let dirName = URL(fileURLWithPath: context.directory).lastPathComponent
        return PanelContextSummary(
            icon: "folder.fill",
            label: dirName.isEmpty ? context.directory : dirName,
            detail: nil
        )
    }

    /// 统一构建命令执行上下文（鼠标点击和搜索回车共用）
    func buildExecutionContext() -> ExecutionContext {
        let desktop = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop")
            .path
        let selection = currentFinderSelection

        if targetIsDesktop {
            if let first = selection.first {
                var isDir: ObjCBool = false
                let exists = FileManager.default.fileExists(atPath: first.path, isDirectory: &isDir)
                let directory = (exists && isDir.boolValue) ? first.path : first.deletingLastPathComponent().path
                return ExecutionContext(
                    filePath: first.path,
                    selectedPaths: selection.map(\.path),
                    directory: directory
                )
            }
            return ExecutionContext(filePath: nil, selectedPaths: [], directory: desktop)
        }

        if let first = selection.first {
            var isDir: ObjCBool = false
            let directory: String
            if FileManager.default.fileExists(atPath: first.path, isDirectory: &isDir) {
                directory = isDir.boolValue ? first.path : first.deletingLastPathComponent().path
            } else if let windowDir = rightClickedWindowDirectory, !windowDir.isEmpty {
                directory = windowDir
            } else {
                directory = FinderService.shared.getCurrentDirectory()
            }
            return ExecutionContext(
                filePath: first.path,
                selectedPaths: selection.map(\.path),
                directory: directory
            )
        }

        if let windowDir = rightClickedWindowDirectory, !windowDir.isEmpty {
            return ExecutionContext(filePath: nil, selectedPaths: [], directory: windowDir)
        }

        let fallbackDir = FinderService.shared.getCurrentDirectory()
        return ExecutionContext(filePath: nil, selectedPaths: [], directory: fallbackDir)
    }

    // 调试方法：打印 Finder 选择（使用 F6 触发）
    func setupDebugHotkey() {
        // 移除之前的监控
        if let m = debugMonitor {
            NSEvent.removeMonitor(m)
        }
        // 单独的监控器检测 F6
        debugMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // F6 = keyCode 97
            if event.keyCode == 97 {
                let result = self.syncGetFinderSelection()
                print("[DEBUG] ===== Finder Selection (F6) =====")
                print("[DEBUG] 选中的文件: \(result.map { $0.lastPathComponent })")
                print("[DEBUG] 完整路径: \(result.map { $0.path })")
                print("[DEBUG] ==================================")
                return nil // 消费事件
            }
            return event
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 初始化存储服务
        _ = StorageService.shared
        lastAccessibilityTrustedState = AXIsProcessTrusted()

        FinderService.shared.onAutomationPermissionDenied = { [weak self] in
            self?.showAutomationPermissionAlertOnce()
        }

        // 提供标准编辑菜单，保证文本框里 ⌘V / ⌘C / ⌘A 等快捷键可用。
        setupEditMenu()

        // 根据配置创建或隐藏菜单栏按钮
        updateStatusItemVisibility()

        // 创建浮动面板
        setupPanel()

        // 隐藏 Dock 图标（菜单栏应用）
        NSApp.setActivationPolicy(.accessory)

        // 监听从系统设置返回后的权限状态变化
        observeAccessibilityPermissionChanges()

        // 检查辅助功能权限
        checkAccessibilityPermission()

        // 监听快捷键设置变化通知
        NotificationCenter.default.addObserver(
            forName: .hotkeySettingsChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.setupGlobalHotKey()
            self?.setupRightClickInterceptor()
        }

        NSApp.activate(ignoringOtherApps: true)

        DispatchQueue.main.async { [weak self] in
            self?.refreshAccessibilityDependentFeatures(reason: "startup")
            self?.schedulePostLaunchAccessibilityRefresh()
        }

        // 调试：监听 Ctrl+Option+Command+D 打印 Finder 选择
        setupDebugHotkey()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            openSettings()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        return true
    }

    private func observeAccessibilityPermissionChanges() {
        guard appActivationObserver == nil else { return }

        appActivationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            self?.refreshAccessibilityDependentFeatures(reason: "app became active")
        }
    }

    private func setupEditMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: LocaleManager.shared.localized("app.settings.title"),
            action: #selector(openSettingsFromMenu),
            keyEquivalent: ","
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Quit QuickHub",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }

    @objc private func openSettingsFromMenu() {
        openSettings()
    }

    private func showWelcome() {
        let welcomeView = WelcomeView { [weak self] in
            UserDefaults.standard.set(true, forKey: "hasSeenWelcomeV1")
            self?.welcomeWindow?.close()
            self?.welcomeWindow = nil
            self?.openSettings()
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 520),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        window.center()
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.contentViewController = NSHostingController(rootView: welcomeView)
        window.level = .floating
        window.makeKeyAndOrderFront(nil)

        self.welcomeWindow = window
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 检查辅助功能权限（全局快捷键需要）
    private func checkAccessibilityPermission() {
        let trusted = AXIsProcessTrusted()
        print("[AppDelegate] 辅助功能权限检查: AXIsProcessTrusted() = \(trusted)")
        print("[AppDelegate] 进程路径: \(Bundle.main.bundlePath)")

        if trusted {
            print("[AppDelegate] 辅助功能权限已授予")
            return
        }

        print("[AppDelegate] 辅助功能权限未授予，自动触发系统权限弹窗")
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
    }

    private func showAccessibilityAlertOnce() {
        guard !accessibilityPromptPresentedThisLaunch else { return }
        accessibilityPromptPresentedThisLaunch = true
        showAccessibilityAlert()
    }

    private func showAccessibilityAlert() {
        guard !accessibilityAlertShown else { return }
        accessibilityAlertShown = true

        let alert = NSAlert()
        alert.messageText = localized("app.accessibility.title")
        alert.informativeText = localized("app.accessibility.message")
        alert.alertStyle = .warning
        alert.addButton(withTitle: localized("app.accessibility.open_settings"))
        alert.addButton(withTitle: localized("app.accessibility.later"))

        if alert.runModal() == .alertFirstButtonReturn {
            // 打开辅助功能设置
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
        }

        accessibilityAlertShown = false
    }

    private func showAutomationPermissionAlertOnce() {
        guard !automationAlertShownThisLaunch else { return }
        automationAlertShownThisLaunch = true

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = localized("app.automation.title")
        alert.informativeText = localized("app.automation.message")
        alert.alertStyle = .warning
        alert.addButton(withTitle: localized("app.accessibility.open_settings"))
        alert.addButton(withTitle: localized("app.accessibility.later"))

        if alert.runModal() == .alertFirstButtonReturn {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    private func schedulePostLaunchAccessibilityRefresh() {
        for delay in [0.35, 1.0, 2.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.refreshAccessibilityDependentFeatures(reason: "post-launch retry \(delay)s")
            }
        }
    }

    private func refreshAccessibilityDependentFeatures(reason: String) {
        let trusted = AXIsProcessTrusted()
        let accessibilityStateChanged = trusted != lastAccessibilityTrustedState

        if accessibilityStateChanged {
            print("[AppDelegate] 辅助功能权限状态变化: \(trusted)")
        }

        lastAccessibilityTrustedState = trusted
        print("[AppDelegate] 刷新辅助功能依赖: \(reason), trusted=\(trusted)")

        if automationAlertShownThisLaunch,
           FinderService.shared.automationPermissionStatus(askUserIfNeeded: false) == .granted {
            automationAlertShownThisLaunch = false
        }

        setupGlobalHotKey()
        setupRightClickInterceptor()
    }

    private func setupStatusItem() {
        if let existing = statusItem {
            NSStatusBar.system.removeStatusItem(existing)
            statusItem = nil
        }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.length = NSStatusItem.squareLength

        if let button = item.button {
            button.imageScaling = .scaleProportionallyDown

            if let image = NSImage(named: "MenuBarIcon")?.copy() as? NSImage {
                image.isTemplate = true
                image.size = NSSize(width: 18, height: 18)
                button.image = image
            } else {
                let fallback = NSImage(systemSymbolName: "command.circle.fill", accessibilityDescription: "QuickHub")
                fallback?.isTemplate = true
                fallback?.size = NSSize(width: 18, height: 18)
                button.image = fallback
            }

            let menu = NSMenu()
            menu.autoenablesItems = false
            let settingsItem = menu.addItem(
                withTitle: LocaleManager.shared.localized("app.settings.title"),
                action: #selector(openSettingsFromMenu),
                keyEquivalent: ""
            )
            settingsItem.target = self
            menu.addItem(.separator())
            let quitItem = menu.addItem(
                withTitle: localized("common.quit"),
                action: #selector(NSApplication.terminate(_:)),
                keyEquivalent: ""
            )
            quitItem.target = NSApp

            item.menu = menu
        }

        item.isVisible = true
        statusItem = item
    }

    private func clearHiddenStatusItemDefaults() {
        let defaults = UserDefaults.standard
        for (key, value) in defaults.dictionaryRepresentation() {
            if key.hasPrefix("NSStatusItem Visible"),
               let num = value as? NSNumber, num.intValue == 0 {
                defaults.removeObject(forKey: key)
            }
        }
    }

    func updateStatusItemVisibility() {
        let shouldShow = StorageService.shared.loadConfig().settings.showMenuBarIcon
        if shouldShow {
            clearHiddenStatusItemDefaults()
            if statusItem == nil {
                setupStatusItem()
            } else {
                statusItem?.isVisible = true
                statusItem?.length = NSStatusItem.squareLength
                statusItem?.button?.needsDisplay = true
            }
        } else {
            if let existing = statusItem {
                NSStatusBar.system.removeStatusItem(existing)
                statusItem = nil
            }
        }
    }

    private func setupPanel() {
        refreshPanelContent(showFooterActions: true, height: 392)
    }

    private func refreshPanelContent(showFooterActions: Bool, height: CGFloat) {
        // 每次刷新都创建新的 PopoverView，确保读取最新配置
        let panelView = PopoverView(
            panelWidth: 280,
            panelHeight: height,
            showsFooterActions: showFooterActions,
            onClose: { [weak self] in
                self?.closePanel()
            }
        )

        let newPanel = SearchPanel(
            contentRect: NSRect(x: 0, y: 0, width: 280, height: height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        newPanel.contentViewController = NSHostingController(rootView: panelView)
        newPanel.isFloatingPanel = true
        newPanel.level = .floating
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        newPanel.isMovableByWindowBackground = true
        newPanel.hidesOnDeactivate = false
        newPanel.backgroundColor = .clear
        newPanel.isOpaque = false
        newPanel.hasShadow = true
        newPanel.titlebarAppearsTransparent = true
        newPanel.titleVisibility = .hidden
        newPanel.becomesKeyOnlyIfNeeded = false
        newPanel.standardWindowButton(.closeButton)?.isHidden = true
        newPanel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        newPanel.standardWindowButton(.zoomButton)?.isHidden = true
        newPanel.setContentSize(NSSize(width: 280, height: height))

        if panel != nil {
            let oldFrame = panel.frame
            panel.orderOut(nil)
            panel = newPanel
            panel.setFrame(oldFrame, display: true)
        } else {
            panel = newPanel
        }
    }

    private func setupGlobalHotKey() {
        // 先移除之前的监听
        if let monitor = globalHotkeyMonitor {
            NSEvent.removeMonitor(monitor)
            globalHotkeyMonitor = nil
        }

        // 读取保存的快捷键配置
        let config = StorageService.shared.loadConfig().settings.hotkey ?? .empty

        guard !config.isEmpty else {
            print("[Hotkey] 快捷键为空，跳过注册")
            GlobalHotkeyManager.shared.unregister()
            return
        }

        let hotkeyString = HotkeyUtil.encode(config)
        print("[Hotkey] 注册快捷键: \(hotkeyString) (keyCode=\(config.keyCode), modifiers=\(config.modifiers))")

        // 全局监听键盘事件（使用 Carbon 吞噬按键事件，防止前台程序受键盘输入影响）
        GlobalHotkeyManager.shared.register(keyCode: config.keyCode, modifiers: config.modifiers) { [weak self] in
            // 重要：没权限时如果强行调用获取 Finder 脚本，在某些 macOS 版本上会因为 Sandbox 或内核限制导致 EXC_BAD_ACCESS
            if !AXIsProcessTrusted() {
                DispatchQueue.main.async {
                    self?.showAccessibilityAlert()
                }
                return
            }

            DispatchQueue.main.async {
                self?.togglePanelFromHotkey()
            }
        }
    }

    private func setupRightClickInterceptor() {
        stopRightClickInterceptor()

        let enabled = StorageService.shared.loadConfig().settings.interceptRightClick
        guard enabled else {
            print("[RightClick] 右键拦截已关闭")
            logger.info("Right click interception disabled")
            return
        }

        guard AXIsProcessTrusted() else {
            print("[RightClick] 辅助功能权限未授予，无法拦截右键")
            logger.error("Accessibility permission missing; cannot install right click event tap")
            return
        }

        let eventMask =
            CGEventMask(1 << CGEventType.rightMouseDown.rawValue) |
            CGEventMask(1 << CGEventType.rightMouseUp.rawValue) |
            CGEventMask(1 << CGEventType.tapDisabledByTimeout.rawValue) |
            CGEventMask(1 << CGEventType.tapDisabledByUserInput.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let eventTap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: rightClickEventTapCallback,
            userInfo: userInfo
        ) else {
            print("[RightClick] 创建右键事件 Tap 失败，请检查辅助功能/输入监控权限")
            logger.error("Failed to create right click event tap")
            return
        }

        rightClickEventTap = eventTap
        rightClickRunLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0)

        if let source = rightClickRunLoopSource {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            CGEvent.tapEnable(tap: eventTap, enable: true)
            print("[RightClick] 右键拦截已启用")
            logger.info("Right click interception enabled")
        }
    }

    fileprivate func shouldOpenQuickHubForRightClick(with flags: CGEventFlags) -> Bool {
        let defaultAction = StorageService.shared.loadConfig().settings.rightClickDefaultAction
        let optionPressed = flags.contains(.maskAlternate)

        switch defaultAction {
        case .quickHub:
            return !optionPressed
        case .systemNative:
            return optionPressed
        }
    }

    fileprivate func evaluateRightClickTarget(at point: CGPoint) -> RightClickTarget? {
        let cocoaLoc = cocoaPoint(fromCGPoint: point)
        guard NSScreen.screens.contains(where: { $0.visibleFrame.contains(cocoaLoc) }) else {
            logger.debug("Right click point \(point.debugDescription, privacy: .public) is outside visible screen frame")
            return nil
        }

        if let accessibilityHit = accessibilityHitUnderCursor(at: point) {
            if accessibilityHit.shouldIntercept {
                if !accessibilityHit.isDesktopSurface {
                    if let windowDir = accessibilityHit.windowDirectoryURL?.path,
                       windowDir.contains("/.Trash") {
                        return nil
                    }
                    if accessibilityHit.windowDirectoryURL == nil,
                       NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder",
                       FinderService.shared.isFinderInTrash() {
                        return nil
                    }
                }

                logger.debug(
                    "Right click accessibility hit owner=\(accessibilityHit.owner, privacy: .public) role=\(accessibilityHit.role, privacy: .public) subrole=\(accessibilityHit.subrole, privacy: .public) desktop=\(accessibilityHit.isDesktopSurface, privacy: .public) item=\(accessibilityHit.itemURL?.path ?? "nil", privacy: .public) windowDir=\(accessibilityHit.windowDirectoryURL?.path ?? "nil", privacy: .public) handle=true"
                )
                return RightClickTarget(
                    clickedOnDesktop: accessibilityHit.isDesktopSurface,
                    itemURL: accessibilityHit.itemURL,
                    windowDirectoryURL: accessibilityHit.windowDirectoryURL
                )
            }

            let normalizedOwner = accessibilityHit.owner.lowercased()
            let mayBeDesktopOverlay =
                normalizedOwner.isEmpty ||
                normalizedOwner.contains("dock") ||
                normalizedOwner.contains("window")

            logger.debug(
                "Right click accessibility hit owner=\(accessibilityHit.owner, privacy: .public) role=\(accessibilityHit.role, privacy: .public) subrole=\(accessibilityHit.subrole, privacy: .public) handle=false"
            )

            if !mayBeDesktopOverlay {
                return nil
            }
        } else {
            logger.debug("Right click accessibility hit not available for point \(point.debugDescription, privacy: .public)")
        }

        let options: CGWindowListOption = [.optionOnScreenOnly]
        guard let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            logger.debug("Right click point \(point.debugDescription, privacy: .public) could not query window list")
            return nil
        }

        for window in windowList {
            guard let boundsDict = window[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                continue
            }

            if bounds.contains(point) {
                let ownerName = window[kCGWindowOwnerName as String] as? String ?? ""
                let windowName = window[kCGWindowName as String] as? String ?? ""
                let layer = window[kCGWindowLayer as String] as? Int ?? -1

                let isDesktopWindow =
                    (ownerName == "Dock" && (windowName.localizedCaseInsensitiveContains("Desktop") || windowName.contains("桌面"))) ||
                    (ownerName == "Window Server" && (windowName.localizedCaseInsensitiveContains("Desktop") || windowName.contains("桌面"))) ||
                    (ownerName == "Finder" && layer < 0)

                let shouldHandle = ownerName == "Finder" || isDesktopWindow

                logger.debug(
                    "Right click hit window owner=\(ownerName, privacy: .public) name=\(windowName, privacy: .public) layer=\(layer, privacy: .public) point=\(point.debugDescription, privacy: .public) handle=\(shouldHandle, privacy: .public)"
                )

                guard shouldHandle else { return nil }

                if !isDesktopWindow,
                   NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder",
                   FinderService.shared.isFinderInTrash() {
                    return nil
                }

                return RightClickTarget(
                    clickedOnDesktop: isDesktopWindow,
                    itemURL: nil,
                    windowDirectoryURL: nil
                )
            }
        }

        logger.debug("Right click point \(point.debugDescription, privacy: .public) did not hit any on-screen window")
        return nil
    }

    private func cocoaPoint(fromCGPoint cgPoint: CGPoint) -> NSPoint {
        let primaryHeight =
            NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height ??
            NSScreen.screens.first?.frame.height ??
            0
        return NSPoint(x: cgPoint.x, y: primaryHeight - cgPoint.y)
    }

    private struct AccessibilityHit {
        let owner: String
        let role: String
        let subrole: String
        let title: String
        let description: String
        let isDesktopSurface: Bool
        let itemURL: URL?
        let windowDirectoryURL: URL?
        let shouldIntercept: Bool
    }

    private func accessibilityHitUnderCursor(at point: CGPoint) -> AccessibilityHit? {
        let systemWide = AXUIElementCreateSystemWide()
        var element: AXUIElement?
        let status = AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &element)
        guard status == .success, let element else {
            return nil
        }

        let owner = accessibilityOwner(for: element)
        let role = accessibilityStringValue(for: kAXRoleAttribute as CFString, element: element) ?? ""
        let subrole = accessibilityStringValue(for: kAXSubroleAttribute as CFString, element: element) ?? ""
        let title = accessibilityStringValue(for: kAXTitleAttribute as CFString, element: element) ?? ""
        let description = accessibilityStringValue(for: kAXDescriptionAttribute as CFString, element: element) ?? ""

        let normalizedOwner = owner.lowercased()
        let isFinderOwner = normalizedOwner.contains("finder")

        // 向上遍历父级，判断是标准 Finder 窗口还是桌面，并提取窗口目录（AXDocument）与鼠标下项目（AXURL）
        var isInsideStandardWindow = false
        var sawDesktopMarker = matchesDesktopMarker(role: role, subrole: subrole, title: title, description: description)
        var itemURL: URL?
        var windowDirectoryURL: URL?

        if isFinderOwner {
            itemURL = accessibilityFileURLValue(for: kAXURLAttribute as CFString, element: element)
        }

        if let axWindow = accessibilityElementValue(for: kAXWindowAttribute as CFString, element: element) {
            let winSubrole = accessibilityStringValue(for: kAXSubroleAttribute as CFString, element: axWindow) ?? ""
            if winSubrole == "AXStandardWindow" {
                isInsideStandardWindow = true
            }
            if isFinderOwner {
                windowDirectoryURL = accessibilityDirectoryURL(fromWindow: axWindow)
            }
        }

        var current: AXUIElement = element
        for depth in 0..<12 {
            guard let parent = accessibilityElementValue(for: kAXParentAttribute as CFString, element: current) else {
                break
            }
            let pRole = accessibilityStringValue(for: kAXRoleAttribute as CFString, element: parent) ?? ""
            let pSubrole = accessibilityStringValue(for: kAXSubroleAttribute as CFString, element: parent) ?? ""
            let pTitle = accessibilityStringValue(for: kAXTitleAttribute as CFString, element: parent) ?? ""
            let pDesc = accessibilityStringValue(for: kAXDescriptionAttribute as CFString, element: parent) ?? ""

            if pRole == "AXWindow" {
                if pSubrole == "AXStandardWindow" {
                    isInsideStandardWindow = true
                }
                if isFinderOwner, windowDirectoryURL == nil {
                    windowDirectoryURL = accessibilityDirectoryURL(fromWindow: parent)
                }
                break
            }

            if isFinderOwner, itemURL == nil, depth < 2,
               !["AXScrollArea", "AXOutline", "AXBrowser", "AXList", "AXSplitGroup"].contains(pRole) {
                itemURL = accessibilityFileURLValue(for: kAXURLAttribute as CFString, element: parent)
            }

            if matchesDesktopMarker(role: pRole, subrole: pSubrole, title: pTitle, description: pDesc) {
                sawDesktopMarker = true
            }

            current = parent
        }

        // 只有在非标准 Finder 窗口内命中桌面标记时，才判定为桌面表面（避免把标题为“桌面/Desktop”的普通 Finder 窗口误判为桌面）
        let isDesktopSurface = !isInsideStandardWindow && sawDesktopMarker

        let shouldIntercept = isFinderOwner || isDesktopSurface

        return AccessibilityHit(
            owner: owner,
            role: role,
            subrole: subrole,
            title: title,
            description: description,
            isDesktopSurface: isDesktopSurface,
            itemURL: itemURL,
            windowDirectoryURL: windowDirectoryURL,
            shouldIntercept: shouldIntercept
        )
    }

    private func matchesDesktopMarker(role: String, subrole: String, title: String, description: String) -> Bool {
        let fields = [role, subrole, title, description]
        for field in fields {
            let lower = field.lowercased()
            if lower.contains("desktop") || field.contains("桌面") {
                return true
            }
        }
        return false
    }

    private func accessibilityOwner(for element: AXUIElement) -> String {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success,
              let app = NSRunningApplication(processIdentifier: pid) else {
            return ""
        }

        let bundleIdentifier = app.bundleIdentifier ?? ""
        if !bundleIdentifier.isEmpty {
            return bundleIdentifier
        }

        return app.localizedName ?? ""
    }

    private func accessibilityStringValue(for attribute: CFString, element: AXUIElement) -> String? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard status == .success else {
            return nil
        }

        return value as? String
    }

    private func accessibilityElementValue(for attribute: CFString, element: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard status == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return (value as! AXUIElement)
    }

    private func accessibilityFileURLValue(for attribute: CFString, element: AXUIElement) -> URL? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard status == .success, let value else {
            return nil
        }

        if let url = value as? URL, url.isFileURL {
            return url.standardizedFileURL
        }
        if let str = value as? String, let url = URL(string: str), url.isFileURL {
            return url.standardizedFileURL
        }
        return nil
    }

    private func accessibilityDirectoryURL(fromWindow window: AXUIElement) -> URL? {
        guard let url = accessibilityFileURLValue(for: kAXDocumentAttribute as CFString, element: window) else {
            return nil
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        return url
    }

    private func stopRightClickInterceptor() {
        if let eventTap = rightClickEventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
        }

        if let source = rightClickRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            rightClickRunLoopSource = nil
        }

        rightClickEventTap = nil
    }

    fileprivate func handleInterceptedRightClick(target: RightClickTarget) {
        targetIsDesktop = target.clickedOnDesktop
        rightClickedItemURL = target.itemURL
        rightClickedWindowDirectory = target.windowDirectoryURL?.path

        let desktopPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop")
            .standardizedFileURL
            .path

        let explicitSelection = FinderService.shared.getExplicitSelection()

        if target.clickedOnDesktop {
            let desktopSelection = explicitSelection.filter {
                $0.deletingLastPathComponent().standardizedFileURL.path == desktopPath
            }
            if let clicked = target.itemURL {
                if desktopSelection.contains(where: { $0.standardizedFileURL.path == clicked.path }) {
                    currentFinderSelection = desktopSelection
                } else {
                    currentFinderSelection = [clicked]
                }
            } else {
                currentFinderSelection = desktopSelection
            }
        } else {
            if let clicked = target.itemURL {
                if explicitSelection.contains(where: { $0.standardizedFileURL.path == clicked.path }) {
                    currentFinderSelection = explicitSelection
                } else {
                    currentFinderSelection = [clicked]
                }
            } else if !explicitSelection.isEmpty {
                if let windowDir = target.windowDirectoryURL?.standardizedFileURL.path {
                    let matchingWindowSelection = explicitSelection.filter {
                        $0.deletingLastPathComponent().standardizedFileURL.path == windowDir
                    }
                    if !matchingWindowSelection.isEmpty {
                        currentFinderSelection = matchingWindowSelection
                    } else {
                        // 右键点击的窗口与当前 Finder 选区不在同一目录，使用被右键窗口自身路径
                        currentFinderSelection = [URL(fileURLWithPath: windowDir)]
                    }
                } else {
                    currentFinderSelection = explicitSelection
                }
            } else if let windowDir = target.windowDirectoryURL {
                currentFinderSelection = [windowDir]
            } else {
                currentFinderSelection = syncGetFinderSelection()
            }
        }

        logger.info("Right click intercepted; opening panel (desktop=\(target.clickedOnDesktop, privacy: .public), selectionCount=\(self.currentFinderSelection.count, privacy: .public))")
        closePanel()
        showPanel(source: .rightClick)
    }

    /// 同步获取 Finder 选择（阻塞直到完成）
    private func syncGetFinderSelection() -> [URL] {
        return FinderService.shared.getSelectedItems()
    }

    /// 在快捷键触发时立即获取 Finder 选择（异步，已废弃）
    private func prefetchFinderSelection() {
        // 旧方法，已被 syncGetFinderSelection 替代
    }

    @objc private func togglePanelFromMenuBar() {
        togglePanel(source: .menuBar)
    }

    @objc private func togglePanelFromHotkey() {
        togglePanel(source: .hotkey)
    }

    private func togglePanel(source: PanelInvocationSource) {
        if panel.isVisible {
            closePanel()
        } else {
            rightClickedItemURL = nil
            rightClickedWindowDirectory = nil

            // 记录打开面板时 Finder 是否为前台（必须在 AppleScript 之前检查）
            let finderIsFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder"
            targetIsDesktop = !finderIsFront

            // 打开面板前获取 Finder 选择
            let selection = targetIsDesktop ? [] : syncGetFinderSelection()

            // 保存当前 Finder 选择
            currentFinderSelection = selection
            print("[AppDelegate] 保存的 Finder 选择: \(currentFinderSelection.map { $0.lastPathComponent })")

            showPanel(source: source)
        }
    }

    private func showPanel(source: PanelInvocationSource) {
        // 刷新面板内容以获取最新配置
        let height = preferredPanelHeight(showFooterActions: source.showsFooterActions)
        refreshPanelContent(showFooterActions: source.showsFooterActions, height: height)

        // 获取鼠标位置
        let mouseLocation = NSEvent.mouseLocation

        // 获取鼠标所在屏幕尺寸（兼容多显示器）
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) ?? NSScreen.main else { return }
        let screenFrame = screen.visibleFrame

        // 面板左上角对齐鼠标位置
        // NSPoint.origin 是面板左下角，macOS 坐标系原点在左下角，Y轴向上
        // 要让面板左上角对齐鼠标，panelOrigin.y = mouseLocation.y - panelHeight
        let verticalLift: CGFloat = 30
        var panelOrigin = NSPoint(
            x: mouseLocation.x,
            y: mouseLocation.y - panel.frame.height + verticalLift
        )

        // 确保面板在屏幕内（右侧边界）
        if panelOrigin.x + panel.frame.width > screenFrame.maxX {
            panelOrigin.x = screenFrame.maxX - panel.frame.width
        }

        // 确保面板在屏幕内（左侧边界）
        if panelOrigin.x < screenFrame.minX {
            panelOrigin.x = screenFrame.minX
        }

        // 确保面板在屏幕内（底部边界）
        if panelOrigin.y < screenFrame.minY {
            panelOrigin.y = screenFrame.minY
        }

        // 确保面板在屏幕内（顶部边界）
        if panelOrigin.y + panel.frame.height > screenFrame.maxY {
            panelOrigin.y = screenFrame.maxY - panel.frame.height
        }

        panel.setFrameOrigin(panelOrigin)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()

        startPanelDismissMonitor()
    }

    private func preferredPanelHeight(showFooterActions: Bool) -> CGFloat {
        let config = StorageService.shared.loadConfig()
        let enabledGroups = config.groups.filter { group in
            group.enabled && group.items.contains(where: { $0.enabled })
        }

        let topChrome: CGFloat = 41
        let contextBar: CGFloat = 24
        let divider: CGFloat = 2
        let footer: CGFloat = showFooterActions ? 32 : 24
        let outerPadding: CGFloat = 10
        let groupTitleHeight: CGFloat = 16
        let rowHeight: CGFloat = 28
        let groupDivider: CGFloat = 8

        var contentHeight: CGFloat = topChrome + contextBar + divider + footer + outerPadding
        for (index, group) in enabledGroups.enumerated() {
            if !group.name.isEmpty {
                contentHeight += groupTitleHeight
            }

            let enabledItems = group.items.filter { $0.enabled }.count
            contentHeight += CGFloat(enabledItems) * rowHeight

            if index != enabledGroups.count - 1 {
                contentHeight += groupDivider
            }
        }

        let minHeight: CGFloat = showFooterActions ? 392 : 360
        let maxHeight: CGFloat = showFooterActions ? 560 : 520
        return min(max(contentHeight, minHeight), maxHeight)
    }

    /// 当前浮动搜索面板是否可见且为焦点窗口（用于严格限定键盘导航拦截范围）
    var isSearchPanelKeyAndVisible: Bool {
        guard let panel else { return false }
        return panel.isVisible && NSApp.keyWindow === panel
    }

    private func closePanel() {
        panel.orderOut(nil)
        stopPanelDismissMonitor()
        NotificationCenter.default.post(name: .quickHubPanelClosed, object: nil)
    }

    // MARK: - 面板关闭

    private func startPanelDismissMonitor() {
        stopPanelDismissMonitor()

        panelDismissMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { [weak self] event in
            guard let self = self, self.panel.isVisible else { return }

            if event.type == .keyDown {
                DispatchQueue.main.async {
                    self.closePanel()
                }
                return
            }

            let mouseLocation = NSEvent.mouseLocation
            if !NSPointInRect(mouseLocation, self.panel.frame) {
                DispatchQueue.main.async {
                    self.closePanel()
                }
            }
        }
    }

    private func stopPanelDismissMonitor() {
        if let monitor = panelDismissMonitor {
            NSEvent.removeMonitor(monitor)
            panelDismissMonitor = nil
        }
    }

    func openSettings(initialCategory: SettingsCategory = .general, focusTarget: AppSettingsFocusTarget? = nil) {
        CommandExecutor.shared.dismissFileInfoPanel()
        closePanel()

        var needsDeferredCentering = false
        if settingsWindow == nil {
            let settingsView = AppSettingsView(initialCategory: initialCategory, focusTarget: focusTarget)
            let hostingController = NSHostingController(rootView: settingsView)
            settingsHostingController = hostingController

            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1120, height: 740),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )

            window.isReleasedWhenClosed = false
            window.title = LocaleManager.shared.localized("app.settings.title")
            window.titlebarAppearsTransparent = true
            window.backgroundColor = .windowBackgroundColor
            window.isOpaque = true
            window.contentViewController = hostingController
            settingsWindow = window
            needsDeferredCentering = true

            if languageObserver == nil {
                languageObserver = NotificationCenter.default.addObserver(
                    forName: .languageChanged,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    DispatchQueue.main.async {
                        self?.settingsWindow?.title = LocaleManager.shared.localized("app.settings.title")
                    }
                }
            }
        } else {
            settingsHostingController?.rootView = AppSettingsView(initialCategory: initialCategory, focusTarget: focusTarget)
        }

        guard let settingsWindow else { return }
        settingsWindow.title = LocaleManager.shared.localized("app.settings.title")
        settingsWindow.backgroundColor = .windowBackgroundColor
        settingsWindow.isOpaque = true
        centerSettingsWindow(settingsWindow)
        settingsWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        // 设置窗口快捷键: Command+W 关闭, Command+Q 退出
        setupSettingsKeyMonitor()

        if needsDeferredCentering {
            DispatchQueue.main.async { [weak self] in
                guard let settingsWindow = self?.settingsWindow else { return }
                self?.centerSettingsWindow(settingsWindow)
            }
        }
    }

    private func centerSettingsWindow(_ window: NSWindow) {
        guard let screen = window.screen ?? NSScreen.main else {
            window.center()
            return
        }

        let visibleFrame = screen.visibleFrame
        let frame = window.frame
        let x = visibleFrame.midX - frame.width / 2
        let y = visibleFrame.midY - frame.height / 2
        window.setFrameOrigin(NSPoint(x: x, y: y))
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    private func setupSettingsKeyMonitor() {
        // 移除旧的 monitor
        if let monitor = settingsKeyMonitor {
            NSEvent.removeMonitor(monitor)
            settingsKeyMonitor = nil
        }

        settingsKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let isCommand = event.modifierFlags.contains(.command)

            // Command+W → 关闭设置窗口
            if isCommand && event.keyCode == 13 {
                self?.settingsWindow?.close()
                return nil
            }

            // Command+Q → 退出应用
            if isCommand && event.keyCode == 12 {
                NSApp.terminate(nil)
                return nil
            }

            return event
        }
    }
}
