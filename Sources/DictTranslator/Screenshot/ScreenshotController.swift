import AppKit

/// ⌥S 截图翻译：系统交互式截图 → Vision OCR → 翻译
@MainActor
final class ScreenshotController {
    static let shared = ScreenshotController()
    private var running = false

    func start() {
        guard !running else { return }
        guard Permissions.hasScreenRecording else {
            // 不在弹窗前同时触发 CGRequestScreenCaptureAccess()，避免系统授权框和应用弹窗同时抢焦点
            let alert = NSAlert()
            alert.messageText = "需要「屏幕录制」权限"
            alert.informativeText = "截图翻译需要屏幕录制权限。请在「系统设置 › 隐私与安全性 › 屏幕与系统音频录制」中勾选「中日英辞典」，然后点「重新打开 App」使权限生效。"
            alert.addButton(withTitle: "打开系统设置")
            alert.addButton(withTitle: "重新打开 App")
            alert.addButton(withTitle: "取消")
            NSApp.activate(ignoringOtherApps: true)
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                Permissions.requestScreenRecording()
                Permissions.openScreenRecordingSettings()
            case .alertSecondButtonReturn:
                AppController.shared.relaunch()
            default: break
            }
            return
        }
        running = true
        // 截图时先把输入窗收起来（固定的除外），取消截图后再恢复
        let wasHidden = InputPanelController.shared.isVisible && !InputPanelController.shared.pinned
        if wasHidden { InputPanelController.shared.close() }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("dict-ocr-\(UUID().uuidString).png")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        // -i 交互选区（空格可切换窗口模式），-x 不播放声音，-o 窗口模式不带阴影
        process.arguments = ["-i", "-x", "-o", url.path]
        process.terminationHandler = { _ in
            Task { @MainActor in
                await self.finish(url: url, restorePanel: wasHidden)
            }
        }
        do {
            try process.run()
        } catch {
            running = false
            InputPanelController.shared.show(status: "无法启动截图：\(error.localizedDescription)")
        }
    }

    private func finish(url: URL, restorePanel: Bool) async {
        defer {
            running = false
            try? FileManager.default.removeItem(at: url)
        }
        // 用户按 Esc 取消时不会生成文件
        guard FileManager.default.fileExists(atPath: url.path),
              let image = NSImage(contentsOf: url),
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else {
            if restorePanel { InputPanelController.shared.show() }
            return
        }

        await recognizeAndTranslate(cg)
    }

    private func recognizeAndTranslate(_ cg: CGImage) async {
        InputPanelController.shared.vm.clear()
        InputPanelController.shared.show(status: "正在识别文字…")
        do {
            let text = try await OCRService.recognizeText(in: cg)
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                InputPanelController.shared.show(status: "截图中没有识别到文字")
            } else {
                InputPanelController.shared.show(text: text, status: "截图识别结果（可编辑后回车重新翻译）", caretAtEnd: true)
            }
        } catch {
            InputPanelController.shared.show(status: "文字识别失败：\(error.localizedDescription)")
        }
    }

    #if DEBUG
    /// 调试：把一张图片当作截图来识别和翻译（生成演示图用）
    func debugRecognize(file: String) {
        guard let image = NSImage(contentsOfFile: file),
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        Task { await recognizeAndTranslate(cg) }
    }
    #endif
}
