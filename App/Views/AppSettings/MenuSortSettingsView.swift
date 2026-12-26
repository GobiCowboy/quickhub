import SwiftUI

struct MenuSortSettingsView: View {
    @Binding var config: AppConfig
    @State private var selectedGroupId: UUID?

    private var nonEmptyGroups: [CommandGroup] {
        config.groups.filter { !$0.items.isEmpty }
    }

    private var activeGroupIndex: Int? {
        if let selectedGroupId,
           let idx = config.groups.firstIndex(where: { $0.id == selectedGroupId && !$0.items.isEmpty }) {
            return idx
        }
        return config.groups.firstIndex(where: { !$0.items.isEmpty })
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SettingsPageHeader(
                    title: localized("menu_sort.title"),
                    subtitle: localized("menu_sort.desc"),
                    icon: "list.bullet"
                )

                SettingsSurface(title: localized("settings.category.menu_sort"), systemImage: "arrow.up.arrow.down") {
                    List {
                        ForEach(config.groups) { group in
                            HStack(spacing: 11) {
                                Image(systemName: "line.3.horizontal")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(.secondary)

                                ZStack {
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(Color.accentColor.opacity(0.16))

                                    Image(systemName: group.icon)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundColor(.accentColor)
                                }
                                .frame(width: 26, height: 26)

                                Text(DefaultGroupNameMapping.localizedGroupName(group.name))
                                    .font(.system(size: 13, weight: .medium))

                                Spacer()

                                if group.items.isEmpty {
                                    Text(localized("menu_sort.empty_group"))
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text(localized("menu_sort.group_items_hint", with: "\(group.items.count)"))
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 4)
                            .listRowBackground(Color.clear)
                        }
                        .onMove { source, destination in
                            config.groups.move(fromOffsets: source, toOffset: destination)
                            StorageService.shared.saveConfig(config)
                            ConfigObserver.shared.refresh()
                        }
                    }
                    .listStyle(.inset)
                    .scrollContentBackground(.hidden)
                    .frame(height: CGFloat(max(config.groups.count, 1)) * 44 + 16)
                }

                if let groupIndex = activeGroupIndex {
                    SettingsSurface(
                        title: DefaultGroupNameMapping.localizedGroupName(config.groups[groupIndex].name),
                        systemImage: "line.3.horizontal.decrease.circle"
                    ) {
                        VStack(alignment: .leading, spacing: 10) {
                            if nonEmptyGroups.count > 1 {
                                FlowLayout(spacing: 6) {
                                    ForEach(nonEmptyGroups) { group in
                                        let isSelected = group.id == config.groups[groupIndex].id
                                        Button {
                                            selectedGroupId = group.id
                                        } label: {
                                            Label(
                                                DefaultGroupNameMapping.localizedGroupName(group.name),
                                                systemImage: group.icon
                                            )
                                            .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(
                                                Capsule(style: .continuous)
                                                    .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05))
                                            )
                                            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }

                            List {
                                ForEach(config.groups[groupIndex].items) { item in
                                    HStack(spacing: 10) {
                                        Image(systemName: "line.3.horizontal")
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundColor(.secondary)

                                        CommandIconChip(item: item, size: 22)

                                        Text(DefaultItemNameMapping.localizedItemName(item.name))
                                            .font(.system(size: 12.5, weight: .medium))
                                            .lineLimit(1)

                                        Spacer()
                                    }
                                    .padding(.vertical, 3)
                                    .listRowBackground(Color.clear)
                                }
                                .onMove { source, destination in
                                    config.groups[groupIndex].items.move(fromOffsets: source, toOffset: destination)
                                    StorageService.shared.saveConfig(config)
                                    ConfigObserver.shared.refresh()
                                }
                            }
                            .listStyle(.inset)
                            .scrollContentBackground(.hidden)
                            .frame(height: min(320, CGFloat(max(config.groups[groupIndex].items.count, 1)) * 38 + 16))
                        }
                    }
                }
            }
            .padding(22)
        }
        .onAppear {
            if selectedGroupId == nil {
                selectedGroupId = nonEmptyGroups.first?.id
            }
        }
    }
}
