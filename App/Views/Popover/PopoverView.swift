import SwiftUI
import AppKit
import UserNotifications

// MARK: - 配置观察器

class ConfigObserver: ObservableObject {
    static let shared = ConfigObserver()

    @Published var config: AppConfig

    private init() {
        self.config = StorageService.shared.loadConfig()
    }

    func refresh() {
        DispatchQueue.main.async {
            self.config = StorageService.shared.loadConfig()
        }
    }
}

// MARK: - PopoverView

struct PopoverView: View {
    private static let openSettingsActionID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    let panelWidth: CGFloat
    let panelHeight: CGFloat
    let showsFooterActions: Bool
    var onClose: (() -> Void)?
    private let panelCornerRadius: CGFloat = 16

    @State private var searchText = ""
    @State private var selectedItemId: UUID?
    @State private var keyMonitor: Any?
    @State private var languageObserver: NSObjectProtocol?
    @State private var panelClosedObserver: NSObjectProtocol?
    @FocusState private var isSearching: Bool
    @StateObject private var configObserver = ConfigObserver.shared
    @State private var refreshTrigger = false  // 用于触发视图刷新

    // 面板过滤逻辑 - 使用计算属性（SwiftUI 标准推荐）
    private var filteredGroups: [CommandGroup] {
        let groups = configObserver.config.groups.filter { group in
            guard group.enabled else { return false }

            let visibleItems = visibleItems(in: group)
            return !visibleItems.isEmpty
        }

        if searchText.isEmpty { return groups }

        return groups.map { group in
            var filteredGroup = group
            filteredGroup.items = visibleItems(in: group)
            return filteredGroup
        }
    }

    private var shouldShowSettingsAction: Bool {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let keywords = ["设置", "打开设置", "偏好设置", "settings", "preferences", "quickhub"]
        return keywords.contains { PinyinMatcher.score($0, query: trimmed) > 0 }
    }

    private var flatVisibleItems: [CommandItem] {
        filteredGroups.flatMap(\.items)
    }

    private var selectableIds: [UUID] {
        var ids = flatVisibleItems.map(\.id)
        if shouldShowSettingsAction {
            ids.append(Self.openSettingsActionID)
        }
        return ids
    }

    private var contextSummary: AppDelegate.PanelContextSummary? {
        AppDelegate.shared?.currentContextSummary()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)

                TextField(localized("popover.search_placeholder"), text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, weight: .regular))
                    .focused($isSearching)
                    .onSubmit {
                        executeSelectedItem()
                    }

                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 9)

            if let summary = contextSummary {
                HStack(spacing: 5) {
                    Image(systemName: summary.icon)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)

                    Text(summary.label)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if let detail = summary.detail {
                        Text("· \(detail)")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer()
                }
                .padding(.horizontal, 13)
                .padding(.bottom, 6)
            }

            Divider()
                .opacity(0.42)

            // 命令列表
            ScrollViewReader { scrollProxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        let groups = filteredGroups

                        if groups.isEmpty && !shouldShowSettingsAction {
                            emptyStateView
                                .frame(maxWidth: .infinity)
                                .padding(.top, 28)
                                .padding(.horizontal, 14)
                        } else {
                            ForEach(groups) { group in
                                GroupSectionView(
                                    group: group,
                                    searchText: searchText,
                                    selectedItemId: $selectedItemId,
                                    onClose: onClose
                                )

                                if group.id != groups.last?.id || shouldShowSettingsAction {
                                    Divider()
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 2)
                                }
                            }

                            if shouldShowSettingsAction {
                                builtInSettingsRow
                                    .id(Self.openSettingsActionID)
                                    .padding(.horizontal, 3)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                    .padding(.horizontal, 3)
                }
                .scrollContentBackground(.hidden)
                .onChange(of: selectedItemId) { newValue in
                    if let newValue {
                        withAnimation(.easeOut(duration: 0.08)) {
                            scrollProxy.scrollTo(newValue, anchor: .center)
                        }
                    }
                }
            }

            Divider()
                .opacity(0.42)

            HStack(spacing: 6) {
                Text(localized("popover.keyboard_hint"))
                    .font(.system(size: 9.5, weight: .regular))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)

                Spacer()

                if showsFooterActions {
                    footerButton(systemName: "gearshape", accessibilityLabel: localized("app.settings.title")) {
                        openSettings()
                    }

                    footerButton(systemName: "power", accessibilityLabel: localized("common.quit")) {
                        quitApp()
                    }
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, showsFooterActions ? 6 : 5)
        }
        .frame(width: panelWidth, height: panelHeight)
        .background(VisualEffectBackground())
        .clipShape(RoundedRectangle(cornerRadius: panelCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: panelCornerRadius, style: .continuous)
                .stroke(Color.primary.opacity(0.06), lineWidth: 1)
        )
        .onChange(of: searchText) { _ in
            syncSelectionToValidEntry()
        }
        .onChange(of: configObserver.config.groups) { _ in
            syncSelectionToValidEntry()
        }
        .onAppear {
            configObserver.refresh()
            syncSelectionToValidEntry()
            installKeyboardMonitor()
            // 确保窗口显示后搜索框立即激活，增加一个小延时防止由于 NSPanel 层级导致的焦点丢失
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                isSearching = true
            }
            if languageObserver == nil {
                languageObserver = NotificationCenter.default.addObserver(
                    forName: .languageChanged,
                    object: nil,
                    queue: .main
                ) { _ in
                    refreshTrigger.toggle()
                }
            }
            if panelClosedObserver == nil {
                panelClosedObserver = NotificationCenter.default.addObserver(
                    forName: .quickHubPanelClosed,
                    object: nil,
                    queue: .main
                ) { _ in
                    removeKeyboardMonitor()
                }
            }
        }
        .onDisappear {
            removeKeyboardMonitor()
            if let observer = languageObserver {
                NotificationCenter.default.removeObserver(observer)
                languageObserver = nil
            }
            if let observer = panelClosedObserver {
                NotificationCenter.default.removeObserver(observer)
                panelClosedObserver = nil
            }
        }
    }

    private var builtInSettingsRow: some View {
        let isSelected = selectedItemId == Self.openSettingsActionID
        return HStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                    .fill(Color.secondary.opacity(isSelected ? 0.28 : 0.18))
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(isSelected ? .white : .secondary)
            }
            .frame(width: 16, height: 16)

            Text(localized("popover.builtin.open_settings"))
                .font(.system(size: 11.5, weight: .regular))
                .foregroundStyle(isSelected ? .white : .primary)
                .lineLimit(1)

            Spacer()

            if isSelected {
                Text("↵")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
        .frame(minHeight: 26)
        .padding(.horizontal, 11)
        .padding(.vertical, 1.5)
        .background(
            Group {
                if isSelected {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color(nsColor: .controlAccentColor).opacity(0.92))
                } else {
                    Color.clear
                }
            }
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                selectedItemId = Self.openSettingsActionID
            }
        }
        .onTapGesture {
            openSettings()
        }
    }

    private func installKeyboardMonitor() {
        removeKeyboardMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // 仅当浮动搜索面板本身可见且为当前 keyWindow 时拦截导航键，绝不干扰弹窗或设置窗口
            guard AppDelegate.shared?.isSearchPanelKeyAndVisible == true else {
                return event
            }

            // 中文等输入法正在拼写选词时，放行按键给输入法
            if let textView = NSApp.keyWindow?.firstResponder as? NSTextView,
               textView.hasMarkedText() {
                return event
            }

            switch event.keyCode {
            case 125: // Down Arrow
                moveSelection(delta: 1)
                return nil
            case 126: // Up Arrow
                moveSelection(delta: -1)
                return nil
            case 53: // Escape
                onClose?()
                return nil
            case 36, 76: // Return / Keypad Enter
                if !selectableIds.isEmpty {
                    executeSelectedItem()
                    return nil
                }
                return event
            default:
                return event
            }
        }
    }

    private func removeKeyboardMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    private func syncSelectionToValidEntry() {
        let ids = selectableIds
        if let current = selectedItemId, ids.contains(current) {
            return
        }
        selectedItemId = ids.first
    }

    private func moveSelection(delta: Int) {
        let ids = selectableIds
        guard !ids.isEmpty else {
            selectedItemId = nil
            return
        }

        guard let current = selectedItemId, let currentIndex = ids.firstIndex(of: current) else {
            selectedItemId = delta >= 0 ? ids.first : ids.last
            return
        }

        let nextIndex = (currentIndex + delta + ids.count) % ids.count
        selectedItemId = ids[nextIndex]
    }

    private func executeSelectedItem() {
        let targetId = selectedItemId ?? selectableIds.first
        guard let targetId else { return }

        if targetId == Self.openSettingsActionID {
            openSettings()
            return
        }

        guard let targetItem = flatVisibleItems.first(where: { $0.id == targetId }) else { return }
        CommandExecutionDispatcher.run(targetItem, onClose: onClose)
    }

    @ViewBuilder
    private var emptyStateView: some View {
        if searchText.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundColor(.secondary.opacity(0.7))

                Text(localized("popover.empty_state_title"))
                    .font(.system(size: 12.5, weight: .semibold))

                Text(localized("popover.empty_state_desc"))
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 220)

                VStack(spacing: 6) {
                    Button(localized("popover.empty_state_starter_pack")) {
                        StorageService.shared.installRecommendedStarterPack()
                        configObserver.refresh()
                        ActionFeedbackHUD.shared.show(message: localized("popover.empty_state_starter_pack"))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button(localized("popover.empty_state_action")) {
                        openSettings()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        } else {
            VStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 20))
                    .foregroundColor(.secondary.opacity(0.7))

                Text(localized("popover.no_results"))
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
            }
        }
    }

    private func visibleItems(in group: CommandGroup) -> [CommandItem] {
        let matchedItems = group.items.filter { item in
            guard item.enabled else { return false }
            return searchText.isEmpty || PinyinMatcher.score(item: item, query: searchText) > 0
        }

        guard !searchText.isEmpty else { return matchedItems }

        return matchedItems.sorted { lhs, rhs in
            let lhsScore = PinyinMatcher.score(item: lhs, query: searchText)
            let rhsScore = PinyinMatcher.score(item: rhs, query: searchText)

            if lhsScore != rhsScore {
                return lhsScore > rhsScore
            }
            return DefaultItemNameMapping.localizedItemName(lhs.name) < DefaultItemNameMapping.localizedItemName(rhs.name)
        }
    }

    private func openSettings() {
        onClose?()
        if let appDelegate = NSApp.delegate as? AppDelegate {
            appDelegate.openSettings()
        }
    }

    private func quitApp() {
        onClose?()
        NSApplication.shared.terminate(nil)
    }

    private func footerButton(systemName: String, accessibilityLabel: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.primary.opacity(0.04))
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(accessibilityLabel))
    }

}

// 供实现系统菜单模糊背景
struct VisualEffectBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .menu
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

extension Notification.Name {
    static let quickHubPanelClosed = Notification.Name("quickHubPanelClosed")
}
