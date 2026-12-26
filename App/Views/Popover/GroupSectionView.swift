import SwiftUI

// MARK: - 分组视图

struct GroupSectionView: View {
    let group: CommandGroup
    let searchText: String
    @Binding var selectedItemId: UUID?
    var onClose: (() -> Void)?

    var body: some View {
        let visibleItems = filteredItems

        if !visibleItems.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                if !group.name.isEmpty {
                    Text(groupName)
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundColor(.secondary.opacity(0.75))
                        .padding(.horizontal, 12)
                        .padding(.top, 5)
                        .padding(.bottom, 2)
                }

                VStack(spacing: 0) {
                    ForEach(visibleItems) { item in
                        CommandItemRow(
                            item: item,
                            isHovered: selectedItemId == item.id,
                            onHover: { isHovered in
                                if isHovered {
                                    selectedItemId = item.id
                                }
                            },
                            onClose: onClose
                        )
                        .id(item.id)
                    }
                }
                .padding(.horizontal, 3)
            }
        }
    }

    /// 本地化的组名
    private var groupName: String {
        DefaultGroupNameMapping.localizedGroupName(group.name)
    }

    private var filteredItems: [CommandItem] {
        let matchedItems = group.items.filter { item in
            item.enabled && (searchText.isEmpty || PinyinMatcher.score(item: item, query: searchText) > 0)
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
}
