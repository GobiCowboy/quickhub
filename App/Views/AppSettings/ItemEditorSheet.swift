import SwiftUI

// MARK: - ItemEditorSheet

struct ItemEditorSheet: View {
    let item: EditableItem
    var onSave: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var name: String = ""
    @State private var originalNameKey: String = ""
    @State private var initialDisplayName: String = ""
    @State private var icon: String = ""
    @State private var command: String = ""
    @State private var targetPath: String = ""
    @State private var template: String = ""
    @State private var fileExtension: String = ""
    @State private var openInTerminal: Bool = true
    @State private var showIconPicker = false

    var body: some View {
        VStack(spacing: 0) {
            // 标题栏
            HStack {
                Text(localized("editor.title"))
                    .font(.headline)
                Spacer()
                Button(action: { dismiss() }) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding()
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            // 表单内容
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // 名称
                    VStack(alignment: .leading, spacing: 8) {
                        Text(localized("editor.field.name"))
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        HStack {
                            TextField(localized("editor.field.name_placeholder"), text: $name)
                                .textFieldStyle(.roundedBorder)
                            Button {
                                if let content = NSPasteboard.general.string(forType: .string) {
                                    name = content
                                }
                            } label: {
                                Image(systemName: "doc.on.clipboard")
                            }
                            .help(localized("common.paste_from_clipboard"))
                        }
                    }

                    // 图标
                    VStack(alignment: .leading, spacing: 8) {
                        Text(localized("editor.field.icon"))
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        HStack {
                            TextField(localized("editor.field.icon_placeholder"), text: $icon)
                                .textFieldStyle(.roundedBorder)
                            Button {
                                if let content = NSPasteboard.general.string(forType: .string) {
                                    icon = content
                                }
                            } label: {
                                Image(systemName: "doc.on.clipboard")
                            }
                            .help(localized("common.paste_from_clipboard"))
                            Button(localized("editor.field.icon_browse")) {
                                openIconPicker()
                            }
                        }
                        Text(localized("editor.field.icon_example"))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    // 类型特定字段
                    switch item {
                    case .template:
                        VStack(alignment: .leading, spacing: 8) {
                            Text(localized("editor.field.extension"))
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            HStack {
                                TextField(localized("editor.field.extension_placeholder"), text: $fileExtension)
                                    .textFieldStyle(.roundedBorder)
                                Button {
                                    if let content = NSPasteboard.general.string(forType: .string) {
                                        fileExtension = content
                                    }
                                } label: {
                                    Image(systemName: "doc.on.clipboard")
                                }
                                .help(localized("common.paste_from_clipboard"))
                            }
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text(localized("editor.field.template"))
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            TextEditor(text: $template)
                                .frame(height: 110)
                                .font(.system(.body, design: .monospaced))
                                .border(Color.secondary.opacity(0.3), width: 1)
                            Text(localized("editor.field.template_placeholder"))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                    case .folderItem:
                        EmptyView()

                    case .app, .folder:
                        VStack(alignment: .leading, spacing: 8) {
                            Text(localized("editor.field.path"))
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            HStack {
                                TextField(localized("common.placeholder.path"), text: $targetPath)
                                    .textFieldStyle(.roundedBorder)
                                Button {
                                    if let content = NSPasteboard.general.string(forType: .string) {
                                        targetPath = content
                                    }
                                } label: {
                                    Image(systemName: "doc.on.clipboard")
                                }
                                .help(localized("common.paste_from_clipboard"))
                            }
                        }

                    case .shell:
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(localized("editor.field.command"))
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                                Spacer()
                                Button {
                                    if let content = NSPasteboard.general.string(forType: .string) {
                                        command = content
                                    }
                                } label: {
                                    Image(systemName: "doc.on.clipboard")
                                }
                                .help(localized("common.paste_from_clipboard"))
                            }
                            TextEditor(text: $command)
                                .frame(height: 100)
                                .font(.system(.body, design: .monospaced))
                                .border(Color.secondary.opacity(0.3), width: 1)
                            Text(localized("editor.field.placeholder"))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        Toggle(localized("editor.execute_in_terminal"), isOn: $openInTerminal)

                    case .bitwardenSearch:
                        Text(localized("editor.bitwarden_no_config"))
                            .foregroundColor(.secondary)

                    case .copyPath:
                        Text(localized("editor.copy_path_no_config"))
                            .foregroundColor(.secondary)

                    case .genericCommand:
                        Text(localized("editor.generic_no_config"))
                            .foregroundColor(.secondary)
                    }
                }
                .padding(20)
            }

            Divider()

            // 按钮栏
            HStack {
                Button(localized("editor.delete")) {
                    deleteItem()
                    dismiss()
                }
                .foregroundColor(.red)

                Spacer()

                Button(localized("editor.cancel")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(localized("editor.save")) {
                    saveChanges()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
            .padding()
        }
        .frame(width: 500, height: 550)
        .sheet(isPresented: $showIconPicker) {
            IconPickerSheet(selectedIcon: $icon)
        }
        .onAppear {
            loadItemData()
        }
    }

    private func loadItemData() {
        let cmdItem: CommandItem
        switch item {
        case .template(let value):
            cmdItem = value
            fileExtension = value.fileExtension ?? ""
            template = value.template ?? ""
        case .folderItem(let value):
            cmdItem = value
        case .app(let value), .folder(let value):
            cmdItem = value
            targetPath = value.targetPath ?? ""
        case .shell(let value):
            cmdItem = value
            command = value.command ?? ""
            openInTerminal = value.openInTerminal ?? true
        case .bitwardenSearch(let value), .copyPath(let value), .genericCommand(let value):
            cmdItem = value
        }

        originalNameKey = cmdItem.name
        let display = DefaultItemNameMapping.localizedItemName(cmdItem.name)
        initialDisplayName = display
        name = display
        icon = cmdItem.icon
    }

    private func saveChanges() {
        switch item {
        case .template(let cmdItem):
            updateItem(cmdItem)
        case .folderItem(let cmdItem):
            updateItem(cmdItem)
        case .app(let cmdItem):
            updateItem(cmdItem)
        case .folder(let cmdItem):
            updateItem(cmdItem)
        case .shell(let cmdItem):
            updateItem(cmdItem)
        case .bitwardenSearch(let cmdItem):
            updateItem(cmdItem)
        case .copyPath(let cmdItem):
            updateItem(cmdItem)
        case .genericCommand(let cmdItem):
            updateItem(cmdItem)
        }
        onSave()
    }

    private func deleteItem() {
        switch item {
        case .template(let cmdItem):
            deleteFromConfig(cmdItem)
        case .folderItem(let cmdItem):
            deleteFromConfig(cmdItem)
        case .app(let cmdItem):
            deleteFromConfig(cmdItem)
        case .folder(let cmdItem):
            deleteFromConfig(cmdItem)
        case .shell(let cmdItem):
            deleteFromConfig(cmdItem)
        case .bitwardenSearch(let cmdItem):
            deleteFromConfig(cmdItem)
        case .copyPath(let cmdItem):
            deleteFromConfig(cmdItem)
        case .genericCommand(let cmdItem):
            deleteFromConfig(cmdItem)
        }
        onSave()
    }

    private func deleteFromConfig(_ item: CommandItem) {
        var config = StorageService.shared.loadConfig()
        for groupIndex in config.groups.indices {
            config.groups[groupIndex].items.removeAll { $0.id == item.id }
        }
        StorageService.shared.saveConfig(config)
    }

    private func openIconPicker() {
        showIconPicker = true
    }

    private func updateItem(_ oldItem: CommandItem) {
        var config = StorageService.shared.loadConfig()

        for groupIndex in config.groups.indices {
            if let itemIndex = config.groups[groupIndex].items.firstIndex(where: { $0.id == oldItem.id }) {
                var updatedItem = oldItem
                updatedItem.name = (name == initialDisplayName) ? originalNameKey : name
                updatedItem.icon = icon

                switch oldItem.type {
                case .createFile:
                    updatedItem.fileExtension = fileExtension
                    updatedItem.template = template
                case .createFolder:
                    break
                case .openFinder, .openApp:
                    updatedItem.targetPath = targetPath
                case .shell:
                    updatedItem.command = command
                    updatedItem.openInTerminal = openInTerminal
                case .copyPath:
                    break
                case .bitwardenSearch:
                    break
                case .moveToTrash, .rename, .cutFile, .copyFile, .pasteFile, .openWith, .shareFile:
                    break
                }

                config.groups[groupIndex].items[itemIndex] = updatedItem
                StorageService.shared.saveConfig(config)
                return
            }
        }
    }
}
