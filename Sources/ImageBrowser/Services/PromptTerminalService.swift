import AppKit

/// 按 `i` 查看当前图片的 AI 生成参数。
///
/// 实现方式：在临时目录生成一个 shell 脚本，再通过 Terminal 的 AppleScript
/// `do script` 在新的顶层交互式 shell 中 `source` 它。命令结束后回到同一个
/// 顶层 shell，不需要手动 `exec` 子 shell，因此不会因多出一个 zsh 导致关闭窗口时
/// 弹出“仍有运行中的进程”；窗口可继续输入命令。首次使用会请求自动化权限。
final class PromptTerminalService {
    static let shared = PromptTerminalService()

    private init() {}

    // 与用户手工执行的命令保持一致。
    private let venvActivatePath = "/Volumes/Library/code/SI/venv/bin/activate"
    private let pinfoPath = "/Volumes/Library/code/SI/older/pinfo.py"
    private let scriptDirectoryName = "ImageBrowserPromptScripts"

    /// 为给定图片生成 `.command` 脚本并在 Terminal 中执行。
    func openPromptTerminal(for image: ImageItem) {
        let fileManager = FileManager.default

        guard fileManager.fileExists(atPath: pinfoPath) else {
            showError("找不到 pinfo.py", detail: pinfoPath)
            return
        }
        guard fileManager.fileExists(atPath: venvActivatePath) else {
            showError("找不到 Python 虚拟环境", detail: venvActivatePath)
            return
        }

        do {
            let scriptURL = try makeScript(imagePath: image.url.path)
            try openInTerminal(scriptURL)
        } catch {
            let nsError = error as NSError
            var detail = nsError.localizedDescription
            if nsError.code == -1743 {
                detail += "\n请在 系统设置 → 隐私与安全性 → 自动化 中允许 ImageBrowser 控制 Terminal。"
            }
            showError("无法在终端中查看 Prompt", detail: detail)
        }
    }

    // MARK: - 生成脚本

    /// 生成供 Terminal 顶层 shell `source` 的脚本。
    ///
    /// - Parameters:
    ///   - venvActivatePath / pinfoPath: 生产调用传 nil，使用固定路径；
    ///     单元测试可注入临时假脚本，验证同一套生成模板能回到顶层交互式 shell。
    func makeScript(
        imagePath: String,
        venvActivatePath: String? = nil,
        pinfoPath: String? = nil
    ) throws -> URL {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent(scriptDirectoryName, isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        cleanOldScripts(in: directory)

        let activatePath = venvActivatePath ?? self.venvActivatePath
        let promptPath = pinfoPath ?? self.pinfoPath
        let scriptURL = directory.appendingPathComponent("IBPrompt-\(UUID().uuidString).zsh")
        let script = """
        #!/bin/zsh
        # 由 ImageBrowser 生成：按 i 查看当前图片的 AI 生成参数。
        source \(shellQuoted(activatePath))
        python \(shellQuoted(promptPath)) \(shellQuoted(imagePath))
        __ib_prompt_status=$?
        echo
        if [ "$__ib_prompt_status" -ne 0 ]; then
          echo "pinfo.py 退出码：$__ib_prompt_status"
        fi
        echo "—— 查看完毕，可直接继续输入命令 ——"
        unset __ib_prompt_status
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: scriptURL.path)
        return scriptURL
    }

    /// zsh 单引号字符串：除单引号本身外不做任何展开；单引号用 `'\''` 转义。
    private func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 将脚本路径安全地嵌入 AppleScript 的字符串字面量。
    private func appleScriptEscaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
    }

    /// Terminal -> AppleScript -> 顶层交互式 shell 的完整脚本命令。
    ///
    /// `do script` 会新建一个普通 Terminal 窗口并把命令交给该窗口的 shell；
    /// 这里显式用 `/bin/zsh -c` 执行 `source`，既保证脚本使用 zsh 语法，又让命令
    /// 结束后回到 Terminal 原本的顶层 shell，而不是留下一个额外交互式子 shell。
    func appleScriptSource(forScriptAt scriptURL: URL) -> String {
        let sourceCommand = "source \(shellQuoted(scriptURL.path))"
        let command = "/bin/zsh -c \(shellQuoted(sourceCommand))"
        let escapedCommand = appleScriptEscaped(command)
        return """
        tell application "Terminal"
            activate
            do script "\(escapedCommand)"
        end tell
        """
    }

    /// 只清理一天前的旧脚本，避免影响刚生成、Terminal 可能还没读完的文件。
    private func cleanOldScripts(in directory: URL) {
        let fileManager = FileManager.default
        guard let items = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }

        let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
        for item in items {
            guard let values = try? item.resourceValues(forKeys: [.contentModificationDateKey]),
                  let modified = values.contentModificationDate,
                  modified < cutoff else { continue }
            try? fileManager.removeItem(at: item)
        }
    }

    // MARK: - 打开 Terminal

    private func openInTerminal(_ scriptURL: URL) throws {
        guard let applescript = NSAppleScript(
            source: appleScriptSource(forScriptAt: scriptURL)
        ) else {
            throw NSError(
                domain: "PromptTerminalService",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "无法创建 Terminal AppleScript"]
            )
        }

        var errorInfo: NSDictionary?
        applescript.executeAndReturnError(&errorInfo)
        if let errorInfo {
            let message = errorInfo[NSAppleScript.errorMessage] as? String
                ?? errorInfo[NSAppleScript.errorBriefMessage] as? String
                ?? "Terminal 返回了未知错误"
            let code = (errorInfo[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 2
            throw NSError(
                domain: "NSAppleScript",
                code: code,
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        }
    }

    private func showError(_ message: String, detail: String) {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = message
            alert.informativeText = detail
            alert.alertStyle = .warning
            alert.addButton(withTitle: "好")
            alert.runModal()
        }
    }
}
