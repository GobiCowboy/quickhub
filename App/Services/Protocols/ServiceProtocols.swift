import Foundation

// MARK: - 存储服务协议

protocol StorageServiceProtocol {
    /// 加载配置
    func loadConfig() -> AppConfig

    /// 保存配置
    func saveConfig(_ config: AppConfig)

    /// 添加分组
    func addGroup(_ group: CommandGroup)

    /// 更新分组
    func updateGroup(_ group: CommandGroup)

    /// 删除分组
    func deleteGroup(_ group: CommandGroup)

    /// 添加命令项到分组
    func addItem(_ item: CommandItem, to group: CommandGroup)

    /// 更新分组中的命令项
    func updateItem(_ item: CommandItem, in group: CommandGroup)

    /// 从分组中删除命令项
    func deleteItem(_ item: CommandItem, from group: CommandGroup)
}

// MARK: - Finder 服务协议

protocol FinderServiceProtocol {
    /// 获取当前 Finder 选中的文件和目录
    func getSelectedItems() -> [URL]

    /// 获取当前目录
    func getCurrentDirectory() -> String

    /// 获取选中的第一个文件/目录的路径
    func getFirstSelectedPath() -> String?
}

// MARK: - 命令执行器协议

protocol CommandExecutorProtocol {
    /// 执行命令
    func execute(_ item: CommandItem, context: ExecutionContext) async throws -> ExecutionResult
}

// MARK: - Bitwarden 服务协议

protocol BitwardenServiceProtocol {
    /// 搜索密码
    func searchPasswords(query: String) async throws -> [BitwardenItem]

    /// 获取密码详情
    func getPassword(itemId: String) async throws -> BitwardenLoginItem?
}

// MARK: - 上下文

struct ExecutionContext {
    var filePath: String?       // 完整文件路径（首个选中项）
    var selectedPaths: [String] // 所有选中的文件/目录路径
    var fileName: String?       // 文件名（不含路径）
    var directory: String       // 所在目录

    init(filePath: String? = nil, selectedPaths: [String] = [], directory: String = "") {
        let normalizedSelected = selectedPaths.filter { !$0.isEmpty }
        let resolvedFilePath = (filePath?.isEmpty == false) ? filePath : normalizedSelected.first
        self.filePath = resolvedFilePath
        if !normalizedSelected.isEmpty {
            self.selectedPaths = normalizedSelected
        } else if let resolvedFilePath {
            self.selectedPaths = [resolvedFilePath]
        } else {
            self.selectedPaths = []
        }
        self.fileName = resolvedFilePath.map { URL(fileURLWithPath: $0).lastPathComponent }
        self.directory = directory

        // 如果没有提供目录，从文件路径推导
        if self.directory.isEmpty, let path = resolvedFilePath {
            self.directory = (path as NSString).deletingLastPathComponent
        }
    }
}

// MARK: - 结果

struct ExecutionResult {
    var success: Bool
    var output: String
}

// MARK: - 错误

enum ExecutionError: LocalizedError {
    case missingCommand
    case missingTemplate
    case missingPath
    case commandFailed(String)
    case executionFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingCommand:
            return localized("error.missing_command")
        case .missingTemplate:
            return localized("error.missing_template")
        case .missingPath:
            return localized("error.missing_path")
        case .commandFailed(let msg):
            return localized("error.command_failed", with: msg)
        case .executionFailed(let msg):
            return localized("error.execution_failed", with: msg)
        }
    }
}
